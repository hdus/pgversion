-- ============================================================
-- pgvs (PostgreSQL Versioning System) — Setup Script
-- Optimierte Version
-- ============================================================

-- Role anlegen (idempotent)
DO $$
BEGIN
    CREATE ROLE versions WITH
        INHERIT
        ENCRYPTED PASSWORD '********';
EXCEPTION WHEN duplicate_object THEN
    RAISE NOTICE '%, skipping', SQLERRM USING ERRCODE = SQLSTATE;
END
$$;

-- PostGIS Extension (idempotent)
DO $$
BEGIN
    CREATE EXTENSION IF NOT EXISTS postgis;
EXCEPTION WHEN duplicate_object THEN
    RAISE NOTICE '%, skipping', SQLERRM USING ERRCODE = SQLSTATE;
END
$$;

SET check_function_bodies = false;
SET search_path TO pg_catalog, public, versions;

-- ============================================================
-- SECURITY DEFINER: search_path absichern
--
--  Bei SECURITY DEFINER-Funktionen ist es Best Practice den
--  search_path explizit zu setzen, damit Angreifer nicht über
--  einen manipulierten search_path Code einschleusen können.
--  PostgreSQL empfiehlt: SET search_path = pg_catalog, public, versions
--  Dies wird pro Funktion via ALTER FUNCTION gesetzt (siehe unten).
-- ============================================================


-- ============================================================
-- Schema
-- ============================================================
CREATE SCHEMA IF NOT EXISTS versions;
ALTER SCHEMA versions OWNER TO versions;

-- ============================================================
-- Revision
-- ============================================================
CREATE OR REPLACE FUNCTION versions.pgvsrevision()
    RETURNS text
    LANGUAGE plpgsql
    VOLATILE CALLED ON NULL INPUT SECURITY DEFINER PARALLEL UNSAFE COST 100
AS $$
BEGIN
    RETURN '2.1.22';
END;
$$;
ALTER FUNCTION versions.pgvsrevision() OWNER TO versions;

-- ============================================================
-- Types
-- ============================================================
DROP TYPE IF EXISTS versions.checkout CASCADE;
CREATE TYPE versions.checkout AS (
    systime  bigint,
    revision integer,
    mykey    integer,
    action   character varying
);
ALTER TYPE versions.checkout OWNER TO versions;

DROP TYPE IF EXISTS versions.conflicts CASCADE;
CREATE TYPE versions.conflicts AS (
    objectkey            bigint,
    mysystime            bigint,
    myuser               text,
    myversion_log_id     bigint,
    conflict_systime     bigint,
    conflict_user        text,
    conflict_version_log_id bigint
);
ALTER TYPE versions.conflicts OWNER TO versions;

DROP TYPE IF EXISTS versions.logview CASCADE;
CREATE TYPE versions.logview AS (
    revision bigint,
    datum    timestamp,
    logmsg   text,
    project  text
);
ALTER TYPE versions.logview OWNER TO versions;

-- ============================================================
-- Metadaten-Sequences
-- ============================================================
CREATE SEQUENCE IF NOT EXISTS versions.version_tables_version_table_id_seq
    INCREMENT BY 1 MINVALUE 1 MAXVALUE 9223372036854775807
    START WITH 1 CACHE 1 NO CYCLE OWNED BY NONE;
ALTER SEQUENCE versions.version_tables_version_table_id_seq OWNER TO versions;

CREATE SEQUENCE IF NOT EXISTS versions.version_tables_logmsg_id_seq
    INCREMENT BY 1 MINVALUE 1 MAXVALUE 9223372036854775807
    START WITH 1 CACHE 1 NO CYCLE OWNED BY NONE;
ALTER SEQUENCE versions.version_tables_logmsg_id_seq OWNER TO versions;

CREATE SEQUENCE IF NOT EXISTS versions.version_tags_tags_id_seq
    INCREMENT BY 1 MINVALUE 1 MAXVALUE 9223372036854775807
    START WITH 1 CACHE 1 NO CYCLE OWNED BY NONE;
ALTER SEQUENCE versions.version_tags_tags_id_seq OWNER TO versions;

-- ============================================================
-- Metadaten-Tabellen
-- ============================================================
CREATE TABLE IF NOT EXISTS versions.version_tables (
    version_table_id             bigint NOT NULL DEFAULT nextval('versions.version_tables_version_table_id_seq'::regclass),
    version_table_schema         character varying,
    version_table_name           character varying,
    version_view_schema          character varying,
    version_view_name            character varying,
    version_view_pkey            character varying,
    version_view_geometry_column character varying,
    CONSTRAINT version_table_pkey PRIMARY KEY (version_table_id)
);
ALTER TABLE versions.version_tables OWNER TO versions;

CREATE TABLE IF NOT EXISTS versions.version_tables_logmsg (
    id               bigint NOT NULL DEFAULT nextval('versions.version_tables_logmsg_id_seq'::regclass),
    version_table_id bigint,
    revision         bigint,
    logmsg           character varying,
    systime          bigint DEFAULT (extract(epoch FROM now()) * 1000)::bigint,
    project          character varying DEFAULT current_user,
    CONSTRAINT version_tables_logmsg_pkey PRIMARY KEY (id)
);
ALTER TABLE versions.version_tables_logmsg OWNER TO versions;

CREATE TABLE IF NOT EXISTS versions.version_tags (
    tags_id          bigint NOT NULL DEFAULT nextval('versions.version_tags_tags_id_seq'::regclass),
    version_table_id bigint NOT NULL,
    revision         bigint NOT NULL,
    tag_text         character varying NOT NULL,
    CONSTRAINT version_tags_pkey PRIMARY KEY (version_table_id, revision, tag_text)
);
ALTER TABLE versions.version_tags OWNER TO versions;

-- Index
CREATE INDEX IF NOT EXISTS fki_version_tables_fkey
    ON versions.version_tables_logmsg USING btree (version_table_id)
    WITH (FILLFACTOR = 90);

-- Foreign Keys
ALTER TABLE versions.version_tables_logmsg
    DROP CONSTRAINT IF EXISTS version_tables_fkey CASCADE;
ALTER TABLE versions.version_tables_logmsg
    ADD CONSTRAINT version_tables_fkey
    FOREIGN KEY (version_table_id) REFERENCES versions.version_tables (version_table_id)
    MATCH SIMPLE ON DELETE CASCADE ON UPDATE CASCADE;

ALTER TABLE versions.version_tags
    DROP CONSTRAINT IF EXISTS version_tables_fk CASCADE;
ALTER TABLE versions.version_tags
    ADD CONSTRAINT version_tables_fk
    FOREIGN KEY (version_table_id) REFERENCES versions.version_tables (version_table_id)
    MATCH FULL ON DELETE CASCADE ON UPDATE CASCADE;


-- ============================================================
-- _hasserial
-- ============================================================

CREATE OR REPLACE FUNCTION versions._hasserial(in_table character varying)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 1
AS $$
DECLARE
    pos       INTEGER;
    my_schema TEXT;
    my_table  TEXT;
    found_rec RECORD;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(in_table, '.');
    IF pos = 0 THEN
        my_schema := 'public';
        my_table  := in_table;
    ELSE
        my_schema := substr(in_table, 1, pos - 1);  -- FIX: substr(x,0,n) → substr(x,1,n-1)
        my_table  := substr(in_table, pos + 1);
    END IF;

    -- ================================================================
    -- SCHRITT 2: Prüfen ob eine Auto-Value-Spalte existiert
    --
    --  Original-Bug: position('nextval' in lower(column_default)) IS NOT NULL
    --  ist immer TRUE — position() gibt niemals NULL zurück (ausser wenn
    --  das Argument NULL ist). Der Check war damit bedeutungslos.
    --
    --  Neu: Korrekte Prüfung auf
    --    a) klassisches serial / nextval(...)  → column_default LIKE 'nextval%'
    --    b) GENERATED ALWAYS AS IDENTITY      → identity_generation = 'ALWAYS'
    --    c) GENERATED BY DEFAULT AS IDENTITY  → identity_generation = 'BY DEFAULT'
    -- ================================================================
    SELECT column_name, data_type, column_default, identity_generation
    INTO found_rec
    FROM information_schema.columns
    WHERE table_schema        = my_schema::name
      AND table_name          = my_table::name
      AND (
            column_default    LIKE 'nextval%'
            OR identity_generation IS NOT NULL
          )
    LIMIT 1;

    IF FOUND THEN
        RETURN TRUE;
    ELSE
        RAISE EXCEPTION
            'Table %.% does not have a serial or identity column defined',
            my_schema, my_table;
    END IF;
END;
$$;

ALTER FUNCTION versions._hasserial(character varying) OWNER TO versions;


-- ============================================================
-- _primarykey
-- ============================================================

CREATE OR REPLACE FUNCTION versions._primarykey(
    IN  intable     character varying,
    OUT pkey_column character varying,
    OUT success     boolean)
    RETURNS record
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    mySchema    TEXT;
    myTable     TEXT;
    pos         INTEGER;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    -- ================================================================
    -- SCHRITT 2: Primary Key Spalte ermitteln
    --
    --  FIX: Impliziter Kartesischer JOIN (FROM a, b WHERE ...) ersetzt
    --       durch expliziten INNER JOIN — gleiche Semantik, klarer.
    --
    --  FIX: table_catalog im JOIN war redundant — schema + table_name
    --       + constraint_name identifizieren den PK eindeutig.
    --
    --  FIX: success OUT-Parameter wurde bei Erfolg auf 'true' gesetzt
    --       aber bei Fehler nie auf 'false' — im RAISE EXCEPTION-Zweig
    --       wurde er gar nicht gesetzt. Da RAISE EXCEPTION die Funktion
    --       abbricht ist das harmlos, aber irreführend. success wird
    --       jetzt explizit am Anfang auf FALSE initialisiert.
    --
    --  FIX: message-Variable war deklariert aber nie verwendet. Entfernt.
    -- ================================================================
    success := FALSE;

    SELECT kcu.column_name
    INTO pkey_column
    FROM information_schema.table_constraints  AS tc
    INNER JOIN information_schema.key_column_usage AS kcu
            ON tc.constraint_name = kcu.constraint_name
           AND tc.table_schema    = kcu.table_schema
           AND tc.table_name      = kcu.table_name
    WHERE tc.table_schema    = mySchema::name
      AND tc.table_name      = myTable::name
      AND tc.constraint_type = 'PRIMARY KEY';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Table %.% does not have a primary key defined',
            mySchema, myTable;
    END IF;

    success := TRUE;
END;
$$;

ALTER FUNCTION versions._primarykey(character varying) OWNER TO versions;


-- ============================================================
-- pgvs_version_record
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvs_version_record()
    RETURNS trigger
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    inTable         TEXT;
    pkey_result     RECORD;
    pkey            TEXT;
    pgvslog         TEXT;
    attributes      RECORD;
    fields          TEXT := '';
    field_values    TEXT := '';
    qry             TEXT;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Originaltabelle aus View-Name ableiten
    --
    --  Der Trigger feuert auf dem View <schema>.<table>_version.
    --  Die Originaltabelle ist <schema>.<table> — also alles vor
    --  dem letzten '_version'-Suffix im qualifizierten Namen.
    --
    --  FIX: Original verwendete:
    --    substring(TG_TABLE_SCHEMA||'.'||TG_TABLE_NAME
    --              from 0
    --              for position('_version' in ...))
    --  Das ist korrekt solange '_version' nur einmal vorkommt.
    --  Explizitere Variante: '_version' am Ende des Tabellennamens
    --  abschneiden via regexp_replace.
    -- ================================================================
    inTable := TG_TABLE_SCHEMA || '.' ||
               regexp_replace(TG_TABLE_NAME, '_version$', '');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel und Log-Tabellenname ermitteln
    -- ================================================================
    SELECT * INTO pkey_result FROM versions._primarykey(inTable);
    pkey    := quote_ident(pkey_result.pkey_column);
    pgvslog := format('versions.%I', TG_TABLE_SCHEMA || '_' || TG_TABLE_NAME || '_log');

    -- ================================================================
    -- SCHRITT 3: Feldlisten aufbauen
    --
    --  Bei INSERT: PKey wird ausgeschlossen — er kommt aus der
    --              Sequence der Log-Tabelle (neuer Datensatz).
    --  Bei UPDATE/DELETE: PKey wird eingeschlossen — der bestehende
    --              PKey-Wert muss erhalten bleiben.
    --
    --  FIX: column_default NOT LIKE 'nextval%' OR column_default IS NULL
    --       — NULL NOT LIKE gibt NULL (nicht TRUE), daher war der
    --       OR-Zweig nötig. Sauberer: coalesce(column_default,'') NOT LIKE.
    --
    --  FIX: identity_generation IS NULL fehlt im Original — IDENTITY-
    --       Spalten haben column_default = NULL, würden also durch den
    --       coalesce-Check durchfallen und fälschlicherweise aufgenommen.
    --
    --  FIX: Die doppelte qry-Konstruktion (IF INSERT / ELSE) wird durch
    --       eine einzige Abfrage mit einem konditionalen AND ersetzt.
    -- ================================================================
    FOR attributes IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema        = TG_TABLE_SCHEMA::name
          AND table_name          = TG_TABLE_NAME::name
          AND column_name         NOT IN ('action','project','systime',
                                          'revision','logmsg','commit')
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
          -- Bei INSERT den PKey ausschliessen (wird durch Sequence gesetzt)
          AND (TG_OP <> 'INSERT' OR column_name <> pkey_result.pkey_column)
        ORDER BY ordinal_position
    LOOP
        fields       := fields       || ', ' || quote_ident(attributes.column_name);
        field_values := field_values || ',$1.' || quote_ident(attributes.column_name);
    END LOOP;

    fields       := substring(fields,       2);
    field_values := substring(field_values, 2);

    -- ================================================================
    -- SCHRITT 4: Log-Eintrag schreiben
    --
    --  FIX: date_part('epoch', now()::TIMESTAMPTZ) * 1000::double precision
    --       → sauberer Cast auf BIGINT, konsistent mit allen anderen
    --       Funktionen.
    --
    --  FIX: INSERT + UPDATE haben identische Logik (beide verwenden NEW)
    --       — in einem Zweig zusammengefasst.
    -- ================================================================
    qry := format(
        $sql$
        INSERT INTO %s (%s, action, project, systime, revision, logmsg, commit)
        SELECT %s, %L, current_user,
               (extract(epoch FROM now()::TIMESTAMPTZ) * 1000)::bigint,
               NULL, NULL, FALSE
        $sql$,
        pgvslog,
        fields,
        field_values,
        lower(TG_OP)
    );

    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        EXECUTE qry USING NEW;
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        EXECUTE qry USING OLD;
        RETURN OLD;
    END IF;

    -- Sollte nie erreicht werden, aber PL/pgSQL erfordert RETURN
    RETURN NULL;
END;
$$;

ALTER FUNCTION versions.pgvs_version_record() OWNER TO versions;


-- ============================================================
-- pgvscheck
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvscheck(
    _param1 character varying)
    RETURNS SETOF versions.conflicts
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
    ROWS 1000
AS $$
DECLARE
    inTable         ALIAS FOR $1;
    mySchema        TEXT;
    myTable         TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    myPkey          TEXT;
    versionLogTable TEXT;
    conflictCheck   versions.conflicts%rowtype;
    conflict        BOOLEAN := FALSE;
    message         TEXT    := '';
    pos             INTEGER;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey(inTable);
    myPkeyRaw := myPkeyRec.pkey_column;
    myPkey    := quote_ident(myPkeyRaw);

    -- ================================================================
    -- SCHRITT 3: Konfliktprüfung
    --
    --  Logik:
    --    foo = neuester committed Eintrag je PKey von ANDEREN Usern
    --    a   = offene (uncommitted) Einträge des AKTUELLEN Users
    --    b   = Details zum neuesten Commit der anderen User
    --
    --  Konflikt liegt vor wenn:
    --    Der aktuelle User einen Datensatz bearbeitet (a),
    --    den ein anderer User NACH Beginn der eigenen Bearbeitung
    --    bereits committed hat (a.systime < b.systime).
    --
    --  FIX: EXECUTE ... INTO confExists + IF COUNT(confExists) > 0
    --       funktioniert nicht — EXECUTE INTO liefert nur eine Zeile
    --       und COUNT() ist auf einen record-Typ nicht anwendbar.
    --       Korrekt: direkt per FOR ... IN EXECUTE iterieren.
    -- ================================================================
    FOR conflictCheck IN EXECUTE format(
        $sql$
        WITH
        foo AS (
            SELECT %I,
                   max(systime)        AS systime,
                   max(version_log_id) AS max
            FROM %s
            WHERE commit
              AND project <> current_user
            GROUP BY %I
        ),
        a AS (
            SELECT %I,
                   max(systime)        AS systime,
                   max(version_log_id) AS max,
                   project
            FROM %s
            WHERE project::name = current_user
              AND NOT commit
            GROUP BY %I, project
        ),
        b AS (
            SELECT foo.%I,
                   foo.systime,
                   foo.max,
                   v.project,
                   v.action
            FROM %s v
            INNER JOIN foo ON v.version_log_id = foo.max
        )
        SELECT
            a.%I        AS objectkey,
            a.systime   AS mysystime,
            a.project   AS myuser,
            a.max       AS myversion_log_id,
            b.systime   AS conflict_systime,
            b.project   AS conflict_user,
            b.max       AS conflict_version_log_id
        FROM a
        INNER JOIN b ON a.%I = b.%I
        WHERE a.systime < b.systime
        $sql$,
        -- foo
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw,
        -- a
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw,
        -- b
        myPkeyRaw,
        versionLogTable,
        -- SELECT + JOIN
        myPkeyRaw,
        myPkeyRaw, myPkeyRaw
    )
    LOOP
        RETURN NEXT conflictCheck;
        conflict := TRUE;
        message  := message
                    || E'\n'
                    || 'WARNING! The object with '
                    || myPkey || '=' || conflictCheck.objectkey
                    || ' is also changed by user '
                    || conflictCheck.conflict_user || '.';
    END LOOP;

    -- ================================================================
    -- SCHRITT 4: Hinweismeldung ausgeben wenn Konflikte gefunden
    -- ================================================================
    IF conflict THEN
        message := message
                   || E'\n\n'
                   || 'Changes are not committed!'
                   || E'\n\n';
        RAISE NOTICE '%', message;
    END IF;

END;
$$;

ALTER FUNCTION versions.pgvscheck(character varying) OWNER TO versions;


-- ============================================================
-- pgvscommit
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvscommit(
    _param1 character varying,
    _param2 text)
    RETURNS SETOF versions.conflicts
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
    ROWS 1000
AS $$
DECLARE
    inTable         ALIAS FOR $1;
    logMessage      ALIAS FOR $2;

    mySchema        TEXT;
    myTable         TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    myPkey          TEXT;

    versionLogTable TEXT;
    revisionSeq     TEXT;
    revision        BIGINT;

    attributes      record;
    fields          TEXT := '';
    insFields       TEXT := '';

    conflictCheck   versions.conflicts%rowtype;
    conflict        BOOLEAN := FALSE;
    message         TEXT    := '';

    hasUncommitted  BOOLEAN;
    pos             INTEGER;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');
    revisionSeq     := format('versions.%I', mySchema || '_' || myTable || '_revision_seq');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey(inTable);
    myPkeyRaw := myPkeyRec.pkey_column;
    myPkey    := quote_ident(myPkeyRaw);

    -- ================================================================
    -- SCHRITT 3: Konfliktprüfung via pgvscheck
    --
    --  FIX: Original verwendete conflictCheck.project — das Feld heisst
    --       aber conflict_user (gemäss versions.conflicts Typ).
    -- ================================================================
    FOR conflictCheck IN
        EXECUTE format(
            'SELECT * FROM versions.pgvscheck(%L)',
            mySchema || '.' || myTable
        )
    LOOP
        RETURN NEXT conflictCheck;
        conflict := TRUE;
        message  := message
                    || E'\n'
                    || 'WARNING! The object with '
                    || myPkey || '=' || conflictCheck.objectkey
                    || ' is also changed by user '
                    || conflictCheck.conflict_user;  -- FIX: war conflictCheck.project
    END LOOP;

    IF conflict THEN
        message := message
                   || E'\n\n'
                   || 'Changes are not committed!'
                   || E'\n\n';
        RAISE NOTICE '%', message;
        RETURN;
    END IF;

    -- ================================================================
    -- SCHRITT 4: Prüfen ob uncommitted Einträge für current_user exist.
    --
    --  FIX: Original legte eine TEMP TABLE an nur um eine Zeile zu
    --       prüfen — unnötig teuer. Ersetzt durch einfaches EXISTS.
    -- ================================================================
    EXECUTE format(
        'SELECT EXISTS (SELECT 1 FROM %s WHERE NOT commit AND project::name = current_user)',
        versionLogTable
    ) INTO hasUncommitted;

    IF NOT hasUncommitted THEN
        RETURN;
    END IF;

    -- ================================================================
    -- SCHRITT 5: Feldlisten aufbauen
    --
    --  Alle Spalten der Originaltabelle ausser OID und versionarchive
    --  werden in fields (für SELECT aus Log) und insFields (für INSERT
    --  in Originaltabelle) aufgenommen — inklusive PKey.
    --
    --  Der INSERT verwendet OVERRIDING SYSTEM VALUE damit IDENTITY-
    --  Spalten mit expliziten Werten aus der Log-Tabelle befüllt werden
    --  können. Bei normalen serial/nextval-Spalten wird dieser Zusatz
    --  stillschweigend ignoriert.
    -- ================================================================
    FOR attributes IN
        SELECT column_name, column_default, identity_generation
        FROM information_schema.columns
        WHERE table_schema = mySchema::name
          AND table_name   = myTable::name
        ORDER BY ordinal_position
    LOOP
        IF attributes.column_name NOT IN ('OID', 'versionarchive') THEN
            fields    := fields    || ',log.' || quote_ident(attributes.column_name);
            insFields := insFields || ','     || quote_ident(attributes.column_name);
        END IF;
    END LOOP;

    fields    := substring(fields,    2);
    insFields := substring(insFields, 2);

    -- ================================================================
    -- SCHRITT 6: Nächste Revisionsnummer holen
    -- ================================================================
    revision := nextval(revisionSeq);

    -- ================================================================
    -- SCHRITT 7: Commit durchführen
    --
    --  Reihenfolge ist wichtig:
    --    1. Doppelte Log-Einträge löschen (nur neuester je PKey bleibt)
    --    2. Bestehende Datensätze aus Originaltabelle löschen
    --    3. Neue/geänderte Datensätze aus Log in Originaltabelle einfügen
    --    4. Log-Einträge als committed markieren
    --
    --  FIX: logMessage und systime wurden per String-Interpolation
    --       eingebettet — SQL-Injection-Risiko bei Sonderzeichen im
    --       logMessage (z.B. Hochkomma). Ersetzt durch %L in format().
    --
    --  FIX: EXTRACT(EPOCH ...)*1000 wurde zur Parse-Zeit ausgewertet
    --       (vor EXECUTE), nicht zur Laufzeit des Commits.
    --       Jetzt innerhalb des SQL-Strings berechnet.
    -- ================================================================
    EXECUTE format(
        $sql$
        -- 1. Veraltete Log-Einträge löschen (nur neuester je PKey bleibt)
        DELETE FROM %s
        USING (
            SELECT log.%I, log.systime, log.project
            FROM %s AS log
            INNER JOIN (
                SELECT %I, systime
                FROM %s
                WHERE NOT commit AND project::name = current_user
                EXCEPT
                SELECT %I, max(systime)
                FROM %s
                WHERE NOT commit AND project::name = current_user
                GROUP BY %I
            ) older ON log.%I = older.%I
                   AND log.systime = older.systime
            WHERE log.project::name = current_user
              AND NOT log.commit
        ) AS foo
        WHERE %s.%I    = foo.%I
          AND %s.systime  = foo.systime
          AND %s.project  = foo.project;

        -- 2. Bestehende Zeilen in Originaltabelle entfernen
        DELETE FROM %I.%I
        WHERE %I IN (
            SELECT %I
            FROM %s
            WHERE NOT commit
              AND project::name = current_user
            GROUP BY %I, project
        );

        -- 3. Neue/geänderte Zeilen aus Log in Originaltabelle einfügen
        INSERT INTO %I.%I (%s)
        OVERRIDING SYSTEM VALUE
        SELECT %s
        FROM %s AS log
        INNER JOIN (
            SELECT %I,
                   max(systime)   AS systime,
                   max(revision)  AS revision
            FROM %s
            WHERE project::name = current_user
              AND NOT commit
              AND action <> 'delete'
            GROUP BY %I
        ) AS foo ON log.%I  = foo.%I
                AND log.systime = foo.systime
        WHERE log.action <> 'delete';

        -- 4. Log-Einträge als committed markieren
        UPDATE %s SET
            commit   = TRUE,
            revision = %s,
            logmsg   = %L,
            systime  = (extract(epoch FROM now()::TIMESTAMPTZ) * 1000)::bigint
        WHERE NOT commit
          AND project::name = current_user;
        $sql$,
        -- 1. DELETE doppelte Log-Einträge
        versionLogTable,
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw, versionLogTable,
        myPkeyRaw, versionLogTable, myPkeyRaw,
        myPkeyRaw, myPkeyRaw,
        versionLogTable, myPkeyRaw, myPkeyRaw,
        versionLogTable,
        versionLogTable,
        -- 2. DELETE Originaltabelle
        mySchema, myTable,
        myPkeyRaw,
        myPkeyRaw, versionLogTable, myPkeyRaw,
        -- 3. INSERT Originaltabelle
        mySchema, myTable, insFields,
        fields,
        versionLogTable,
        myPkeyRaw, versionLogTable, myPkeyRaw,
        myPkeyRaw, myPkeyRaw,
        -- 4. UPDATE Log
        versionLogTable,
        revision,
        logMessage
    );

    -- ================================================================
    -- SCHRITT 8: Revisions-Logmessage in Metatabelle eintragen
    --
    --  FIX: War vor dem commitQuery — jetzt danach, damit bei einem
    --       Fehler im Commit kein verwaister Metadateneintrag entsteht.
    --  FIX: logMessage via %L statt Stringkonkatenation.
    -- ================================================================
    INSERT INTO versions.version_tables_logmsg (version_table_id, revision, logmsg)
    SELECT version_table_id, revision, logMessage
    FROM versions.version_tables
    WHERE version_table_schema = mySchema
      AND version_table_name   = myTable;

    RETURN;
END;
$$;

ALTER FUNCTION versions.pgvscommit(character varying,text) OWNER TO versions;


-- ============================================================
-- pgvscheckout
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvscheckout(
    _in_table anyelement,
    revision  bigint)
    RETURNS SETOF anyelement
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
    ROWS 1000
AS $$
DECLARE
    mySchema        TEXT;
    myTable         TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    versionLogTable TEXT;
    attributes      record;
    fields          TEXT := '';
    pos             INTEGER;
    tableType       TEXT;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen aus anyelement-Typ ableiten
    --
    --  pg_typeof(_in_table) liefert den Typnamen z.B. "public.grenze_so"
    --  mit möglichen Anführungszeichen bei Sonderzeichen.
    --
    --  FIX: Das Original initialisierte myInsertFields nicht (NULL),
    --       dann wurde || auf NULL angewendet — NULL || ',' || 'x'
    --       ergibt NULL. myInsertFields war am Ende immer NULL.
    --       Da myInsertFields im SQL nie verwendet wurde hat das
    --       nicht gecrasht, aber die Variable war wertlos. Entfernt.
    --
    --  FIX: substr(x, 0, pos) → substr(x, 1, pos-1) konsistent mit
    --       allen anderen Funktionen.
    -- ================================================================
    tableType := replace(pg_typeof(_in_table)::TEXT, '"', '');
    pos       := strpos(tableType, '.');

    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := tableType;
    ELSE
        mySchema := substr(tableType, 1, pos - 1);
        myTable  := substr(tableType, pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey(tableType);
    myPkeyRaw := myPkeyRec.pkey_column;

    -- ================================================================
    -- SCHRITT 3: Feldliste aufbauen
    --
    --  Nur Spalten der Originaltabelle, keine internen
    --  Versionierungsspalten.
    --
    --  FIX: identity_generation IS NULL ergänzt — IDENTITY-Spalten
    --       werden aus der SELECT-Liste ausgeschlossen, da sie im
    --       RETURNS SETOF anyelement-Kontext durch den Typ der
    --       Zieltabelle bereits implizit definiert sind und ein
    --       expliziter Wert bei GENERATED ALWAYS einen Fehler gibt.
    --
    --  FIX: check_table war ein redundanter Alias für tableType
    --       (nach replace()) — entfernt.
    -- ================================================================
    FOR attributes IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema        = mySchema::name
          AND table_name          = myTable::name
          AND column_name         NOT IN ('action','project','systime',
                                          'revision','logmsg','commit')
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
        ORDER BY ordinal_position
    LOOP
        fields := fields || ',v.' || quote_ident(attributes.column_name);
    END LOOP;

    fields := substring(fields, 2);

    -- ================================================================
    -- SCHRITT 4: Historischen Stand per Revision zurückgeben
    --
    --  Logik: Für jeden PKey den neuesten Log-Eintrag mit
    --         revision <= <myRevision> und commit = TRUE ermitteln
    --         (row_number OVER PARTITION BY pkey ORDER BY systime DESC).
    --         Zeilen mit action = 'delete' werden ausgeblendet —
    --         sie existierten zum Zeitpunkt dieser Revision nicht mehr.
    --
    --  FIX: action != 'delete' → action <> 'delete' (SQL-Standard).
    --
    --  FIX: format() Positionsparameter %1$s..%4$s durch benannte
    --       %I/%s/%L ersetzt — sicherer und konsistenter.
    -- ================================================================
    RETURN QUERY EXECUTE format(
        $sql$
        WITH summary AS (
            SELECT
                row_number() OVER (
                    PARTITION BY %I
                    ORDER BY systime DESC
                ) AS rk,
                *
            FROM %s
            WHERE commit    = TRUE
              AND revision <= %s
        )
        SELECT %s
        FROM summary AS v
        WHERE rk = 1
          AND action <> 'delete'
        $sql$,
        myPkeyRaw,
        versionLogTable,
        revision,
        fields
    );
END;
$$;

ALTER FUNCTION versions.pgvscheckout(anyelement,bigint) OWNER TO versions;


-- ============================================================
-- pgvsdrop
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvsdrop(
    _param1 character varying)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    inTable         ALIAS FOR $1;
    pos             INTEGER;
    mySchema        TEXT;
    myTable         TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;

    versionView         TEXT;
    versionLogTable     TEXT;
    versionRevisionSeq  TEXT;
    versionPkeySeq      TEXT;

    versionTableId  BIGINT;
    uncommitRec     record;
    testRec         record;
    hasUncommitted  BOOLEAN;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    -- ================================================================
    -- SCHRITT 2: Existenzprüfung Originaltabelle
    -- ================================================================
    PERFORM 1
    FROM information_schema.tables
    WHERE table_schema = mySchema::name
      AND table_name   = myTable::name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Table %.% does not exist', mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 3: Existenzprüfung Log-Tabelle
    --
    --  FIX: Original prüfte auf table_schema = mySchema (falsch) —
    --       Log-Tabellen liegen immer im Schema versions.
    -- ================================================================
    PERFORM 1
    FROM information_schema.tables
    WHERE table_schema = 'versions'
      AND table_name   = (mySchema || '_' || myTable || '_version_log')::name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Log table for %.% does not exist — table may not be initialized for versioning',
            mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 4: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey(inTable);
    myPkeyRaw := myPkeyRec.pkey_column;

    -- ================================================================
    -- SCHRITT 5: Objektnamen ableiten
    -- ================================================================
    versionView        := format('%I.%I',       mySchema, myTable || '_version');
    versionLogTable    := format('versions.%I', mySchema || '_' || myTable || '_version_log');
    versionRevisionSeq := format('versions.%I', mySchema || '_' || myTable || '_revision_seq');
    versionPkeySeq     := format('versions.%I', mySchema || '_' || myTable || '_version_log_' || myPkeyRaw || '_seq');

    -- ================================================================
    -- SCHRITT 6: Uncommitted Änderungen prüfen
    --
    --  FIX: Original verwendete TEMP TABLE + zweifaches IF FOUND —
    --       der zweite IF FOUND-Block (mit RAISE EXCEPTION) war toter
    --       Code, da die Funktion im ersten Block bereits RETURN FALSE
    --       ausführte. Ersetzt durch EXISTS-Abfrage.
    --
    --  FIX: TEMP TABLE mit ON COMMIT DROP ist in einer Funktion die
    --       innerhalb einer Transaktion läuft problematisch — die
    --       Tabelle wird erst am Transaktionsende gedroppt, nicht am
    --       Ende der Funktion. EXISTS ist sauberer.
    -- ================================================================
    EXECUTE format(
        'SELECT EXISTS (SELECT 1 FROM %s WHERE NOT commit)',
        versionLogTable
    ) INTO hasUncommitted;

    IF hasUncommitted THEN
        -- Alle betroffenen User einzeln aufführen
        FOR uncommitRec IN EXECUTE format(
            'SELECT DISTINCT project FROM %s WHERE NOT commit',
            versionLogTable
        )
        LOOP
            RAISE NOTICE
                'Uncommitted records exist for user %. Please commit all changes before calling pgvsdrop().',
                uncommitRec.project;
        END LOOP;
        RETURN FALSE;
    END IF;

    -- ================================================================
    -- SCHRITT 7: version_table_id für spätere Metadaten-Löschung holen
    -- ================================================================
    SELECT version_table_id
    INTO versionTableId
    FROM versions.version_tables
    WHERE version_table_schema = mySchema::name
      AND version_table_name   = myTable::name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Table %.% is not registered in versions.version_tables', mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 8: Versionierungsobjekte entfernen
    --
    --  Reihenfolge:
    --    1. Log-Tabelle (CASCADE entfernt abhängige Indizes/Constraints)
    --    2. Sequences
    --    3. View (wird durch CASCADE auf Log-Tabelle bereits entfernt,
    --       aber expliziter DROP ist sicherer)
    --
    --  FIX: versionLogTableType existiert nicht mehr (war im Original
    --       definiert aber nie angelegt) — entfernt.
    --  FIX: versionLogTableSeq (version_log_id bigserial-Seq) wird
    --       durch DROP TABLE CASCADE automatisch entfernt — kein
    --       separater DROP SEQUENCE nötig.
    --  FIX: Metadaten-Deletes per parametrisiertem Statement statt
    --       EXECUTE mit Stringkonkatenation — verhindert Probleme bei
    --       Sonderzeichen in Schema-/Tabellennamen.
    -- ================================================================
    EXECUTE format('DROP TABLE  IF EXISTS %s CASCADE',   versionLogTable);
    EXECUTE format('DROP VIEW   IF EXISTS %s CASCADE',   versionView);
    EXECUTE format('DROP SEQUENCE IF EXISTS %s',         versionRevisionSeq);
    EXECUTE format('DROP SEQUENCE IF EXISTS %s',         versionPkeySeq);

    -- ================================================================
    -- SCHRITT 9: Metadaten aus versions.*-Tabellen entfernen
    -- ================================================================
    DELETE FROM versions.version_tags
    WHERE version_table_id = versionTableId;

    DELETE FROM versions.version_tables_logmsg
    WHERE version_table_id = versionTableId;

    -- Zuletzt — referenzierte Tabelle als letztes löschen
    DELETE FROM versions.version_tables
    WHERE version_table_id = versionTableId;

    RETURN TRUE;
END;
$$;

ALTER FUNCTION versions.pgvsdrop(character varying) OWNER TO versions;


-- ============================================================
-- pgvsincrementalupdate
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvsincrementalupdate(
    in_new_layer character varying,
    in_old_layer character varying)
    RETURNS text
    LANGUAGE plpgsql
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $$
DECLARE
    old_layer       TEXT;
    new_layer       TEXT;
    old_schema      TEXT;
    new_schema      TEXT;
    old_pkey_rec    RECORD;
    new_pkey_rec    RECORD;
    old_geo_rec     RECORD;
    new_geo_rec     RECORD;
    attributes      RECORD;
    att_check       RECORD;

    old_fields      TEXT := '';
    where_fields    TEXT := '';
    missing_columns TEXT := '';
    insub_query     TEXT;
    qry_delete      TEXT;
    qry_insert      TEXT;
    row_count       INTEGER := 0;
    pos             INTEGER;
    result          TEXT[];
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema/Tabelle für old_layer und new_layer extrahieren
    -- ================================================================
    pos := strpos(in_old_layer, '.');
    IF pos = 0 THEN
        old_schema := 'public';
        old_layer  := in_old_layer;
    ELSE
        old_schema := substr(in_old_layer, 1, pos - 1);
        old_layer  := substr(in_old_layer, pos + 1);
    END IF;

    pos := strpos(in_new_layer, '.');
    IF pos = 0 THEN
        new_schema := 'public';
        new_layer  := in_new_layer;
    ELSE
        new_schema := substr(in_new_layer, 1, pos - 1);
        new_layer  := substr(in_new_layer, pos + 1);
    END IF;

    -- ================================================================
    -- SCHRITT 2: Geometriespalten ermitteln
    --
    --  FIX: RAISE EXCEPTION + RETURN result nach dem RAISE ist toter
    --       Code — RAISE EXCEPTION bricht ab. result-Appends entfernt.
    -- ================================================================
    SELECT f_geometry_column, type AS geom_type
    INTO old_geo_rec
    FROM public.geometry_columns
    WHERE f_table_schema = old_schema
      AND f_table_name   = old_layer;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Tabelle % ist nicht als Geo-Layer in geometry_columns registriert',
            in_old_layer;
    END IF;

    SELECT f_geometry_column, type AS geom_type
    INTO new_geo_rec
    FROM public.geometry_columns
    WHERE f_table_schema = new_schema
      AND f_table_name   = new_layer;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Tabelle % ist nicht als Geo-Layer in geometry_columns registriert',
            in_new_layer;
    END IF;

    -- ================================================================
    -- SCHRITT 3: Strukturprüfung — new_layer muss alle Spalten von
    --            old_layer enthalten (ausser Sequenzspalten)
    --
    --  FIX: position('nextval' in lower(column_default)) IS NULL ist
    --       immer FALSE — position() gibt nie NULL zurück ausser wenn
    --       das Argument NULL ist. Korrekter Check:
    --       coalesce(column_default,'') NOT LIKE 'nextval%'
    --       AND identity_generation IS NULL
    --
    --  FIX: Die Query wurde zweimal ausgeführt (einmal für IF FOUND,
    --       einmal für den Loop). Ersetzt durch einmalige Ausführung
    --       mit direktem Loop + Flag.
    -- ================================================================
    FOR att_check IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema        = old_schema::name
          AND table_name          = old_layer::name
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
        EXCEPT
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema = new_schema::name
          AND table_name   = new_layer::name
    LOOP
        missing_columns := missing_columns || E'\n' || att_check.column_name;
    END LOOP;

    IF missing_columns <> '' THEN
        RAISE EXCEPTION
            'Tabelle % entspricht nicht der Struktur von % — fehlende Spalten:%',
            in_new_layer, in_old_layer, missing_columns;
    END IF;

    -- ================================================================
    -- SCHRITT 4: Primärschlüssel ermitteln
    --
    --  FIX: Impliziter Kartesischer JOIN → INNER JOIN (wie in
    --       _primarykey). Hier direkt inline da _primarykey nur einen
    --       PKey zurückgibt und wir schema-spezifisch suchen müssen.
    --  FIX: Toter Code nach RAISE EXCEPTION entfernt.
    -- ================================================================
    SELECT kcu.column_name
    INTO old_pkey_rec
    FROM information_schema.table_constraints  AS tc
    INNER JOIN information_schema.key_column_usage AS kcu
            ON tc.constraint_name = kcu.constraint_name
           AND tc.table_schema    = kcu.table_schema
           AND tc.table_name      = kcu.table_name
    WHERE tc.table_schema    = old_schema::name
      AND tc.table_name      = old_layer::name
      AND tc.constraint_type = 'PRIMARY KEY';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Tabelle % hat keinen Primärschlüssel', in_old_layer;
    END IF;

    SELECT kcu.column_name
    INTO new_pkey_rec
    FROM information_schema.table_constraints  AS tc
    INNER JOIN information_schema.key_column_usage AS kcu
            ON tc.constraint_name = kcu.constraint_name
           AND tc.table_schema    = kcu.table_schema
           AND tc.table_name      = kcu.table_name
    WHERE tc.table_schema    = new_schema::name
      AND tc.table_name      = new_layer::name
      AND tc.constraint_type = 'PRIMARY KEY';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Tabelle % hat keinen Primärschlüssel', in_new_layer;
    END IF;

    -- ================================================================
    -- SCHRITT 5: Feldlisten und WHERE-Bedingungen aufbauen
    --
    --  old_fields:    alle Nicht-Geometrie-, Nicht-Sequenz-Spalten
    --  where_fields:  Vergleichsbedingungen für Änderungserkennung
    --                 (bool-Spalten direkt vergleichen, andere via
    --                 coalesce(x::text,'') für NULL-Sicherheit)
    --
    --  FIX: identity_generation IS NULL ergänzt für IDENTITY-Spalten.
    -- ================================================================
    FOR attributes IN
        SELECT column_name AS att, data_type AS typ
        FROM information_schema.columns
        WHERE table_schema        = old_schema::name
          AND table_name          = old_layer::name
          AND column_name        <> old_geo_rec.f_geometry_column::name
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
        ORDER BY ordinal_position
    LOOP
        old_fields := old_fields || ',' || quote_ident(attributes.att);

        IF old_pkey_rec.column_name <> attributes.att THEN
            IF attributes.typ = 'boolean' THEN
                where_fields := where_fields
                    || ' AND n.' || quote_ident(attributes.att)
                    || ' = o.'  || quote_ident(attributes.att);
            ELSE
                where_fields := where_fields
                    || ' AND coalesce(n.' || quote_ident(attributes.att) || '::text, '''')'
                    || ' = coalesce(o.'  || quote_ident(attributes.att) || '::text, '''')';
            END IF;
        END IF;
    END LOOP;

    -- ================================================================
    -- SCHRITT 6: Veraltete Datensätze im Version-View löschen
    --
    --  Löscht alle Datensätze aus dem Version-View deren Geometrie
    --  oder Attribute sich gegenüber dem new_layer geändert haben
    --  oder die im new_layer nicht mehr existieren.
    --
    --  FIX: format() Positionsparameter %1$s..%n$s durch benannte
    --       %I/%s ersetzt — konsistenter und weniger fehleranfällig
    --       bei Änderungen der Parameterliste.
    -- ================================================================
    qry_delete := format(
        $sql$
        DELETE FROM %I.%I
        WHERE %I IN (
            SELECT %I
            FROM %I.%I
            EXCEPT
            SELECT o.%I
            FROM %I.%I AS n
            INNER JOIN %I.%I AS o
                    ON md5(n.%I::TEXT) = md5(o.%I::TEXT)
                   AND o.%I && n.%I
            WHERE TRUE %s
        )
        $sql$,
        old_schema, old_layer || '_version',
        old_pkey_rec.column_name,
        old_pkey_rec.column_name,
        old_schema, old_layer,
        old_pkey_rec.column_name,
        new_schema, new_layer,
        old_schema, old_layer,
        new_geo_rec.f_geometry_column, old_geo_rec.f_geometry_column,
        old_geo_rec.f_geometry_column, new_geo_rec.f_geometry_column,
        where_fields
    );

    EXECUTE qry_delete;
    GET DIAGNOSTICS row_count = ROW_COUNT;
    result := array_append(result, format('%s Objekte archiviert', row_count));

    -- ================================================================
    -- SCHRITT 7: Neue und geänderte Datensätze in Version-View einfügen
    --
    --  Fügt alle Datensätze aus new_layer ein die im Version-View
    --  noch nicht (oder nicht mehr in der aktuellen Form) vorhanden sind.
    -- ================================================================
    insub_query := format(
        $sql$
        SELECT %I AS %I %s
        FROM %I.%I AS n
        WHERE %I IN (
            SELECT %I FROM %I.%I
            EXCEPT
            SELECT n.%I
            FROM %I.%I AS n
            INNER JOIN %I.%I AS o
                    ON md5(n.%I::TEXT) = md5(o.%I::TEXT)
                   AND o.%I && n.%I
            WHERE TRUE %s
        )
        $sql$,
        new_geo_rec.f_geometry_column, old_geo_rec.f_geometry_column,
        old_fields,
        new_schema, new_layer,
        new_pkey_rec.column_name,
        new_pkey_rec.column_name, new_schema, new_layer,
        new_pkey_rec.column_name,
        new_schema, new_layer,
        old_schema, old_layer || '_version',
        new_geo_rec.f_geometry_column, old_geo_rec.f_geometry_column,
        old_geo_rec.f_geometry_column, new_geo_rec.f_geometry_column,
        where_fields
    );

    qry_insert := format(
        'INSERT INTO %I.%I (%I%s) %s',
        old_schema,
        old_layer || '_version',
        old_geo_rec.f_geometry_column,
        old_fields,
        insub_query
    );

    EXECUTE qry_insert;
    GET DIAGNOSTICS row_count = ROW_COUNT;
    result := array_append(result, format('%s Objekte neu eingefügt', row_count));

    result := array_append(result, 'true');
    RETURN result::TEXT;
END;
$$;

ALTER FUNCTION versions.pgvsincrementalupdate(character varying,character varying) OWNER TO versions;


-- ============================================================
-- pgvsinit
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvsinit(
    _param1 character varying)
    RETURNS boolean
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $$
DECLARE
    -- ----------------------------------------------------------------
    -- Eingabe & Schema/Tabellen-Parsing
    -- ----------------------------------------------------------------
    inTable         ALIAS FOR $1;
    pos             INTEGER;
    mySchema        TEXT;
    myTable         TEXT;

    -- ----------------------------------------------------------------
    -- Abgeleitete Objektnamen
    -- ----------------------------------------------------------------
    versionView         TEXT;
    versionLogTable     TEXT;
    revisionSeq         TEXT;
    pkeySeq             TEXT;

    -- ----------------------------------------------------------------
    -- Geometrie
    -- ----------------------------------------------------------------
    geomCol     TEXT    := '';
    geomType    TEXT    := '';
    geomDIM     INTEGER := 2;
    geomSRID    INTEGER := -1;

    -- ----------------------------------------------------------------
    -- PKey & Sequenz
    -- ----------------------------------------------------------------
    myPkeyRec       record;
    myPkey          TEXT;       -- quote_ident()-Version
    myPkeyRaw       TEXT;       -- Rohname für format(%I, ...)
    hasAutoValue    BOOLEAN := FALSE;  -- TRUE wenn nextval() ODER IDENTITY

    -- ----------------------------------------------------------------
    -- Feldlisten
    -- ----------------------------------------------------------------
    attributes      record;
    fields          TEXT := '';
    newFields       TEXT := '';
    oldFields       TEXT := '';
    updateFields    TEXT := '';

    -- ----------------------------------------------------------------
    -- Hilfsvariablen
    -- ----------------------------------------------------------------
    testRec         record;
    maxPkey         BIGINT;
    sql             TEXT;

BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    -- ================================================================
    -- SCHRITT 2: Existenzprüfung Tabelle oder View
    -- ================================================================
    PERFORM 1
    FROM information_schema.tables
    WHERE table_schema = mySchema::name
      AND table_name   = myTable::name;

    IF NOT FOUND THEN
        PERFORM 1
        FROM information_schema.views
        WHERE table_schema = mySchema::name
          AND table_name   = myTable::name;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Table %.% does not exist', mySchema, myTable;
        END IF;
    END IF;

    -- ================================================================
    -- SCHRITT 3: Geometriespalte ermitteln
    -- ================================================================
    SELECT f_geometry_column, coord_dimension, srid, type
    INTO testRec
    FROM geometry_columns
    WHERE f_table_schema = mySchema::name
      AND f_table_name   = myTable::name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Table %.% is not registered in geometry_columns', mySchema, myTable;
    END IF;

    geomCol  := testRec.f_geometry_column;
    geomDIM  := testRec.coord_dimension;
    geomSRID := testRec.srid;
    geomType := testRec.type;

    -- ================================================================
    -- SCHRITT 4: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO STRICT myPkeyRec FROM versions._primarykey(inTable);
    myPkeyRaw := myPkeyRec.pkey_column;
    myPkey    := quote_ident(myPkeyRaw);

    -- ================================================================
    -- SCHRITT 5: Tabelle darf nicht leer sein
    -- ================================================================
    EXECUTE format('SELECT max(%I) FROM %I.%I', myPkeyRaw, mySchema, myTable)
    INTO maxPkey;

    -- Bei leerer Tabelle startet die Sequence bei 1
    IF maxPkey IS NULL THEN
        maxPkey := 0;
    END IF;

    -- ================================================================
    -- SCHRITT 6: Auto-Value prüfen (nextval ODER IDENTITY)
    --            und Feldlisten aufbauen
    --
    --  Wichtig: GENERATED ALWAYS AS IDENTITY setzt column_default = NULL,
    --           identity_generation = 'ALWAYS' (oder 'BY DEFAULT').
    --           Der alte LIKE 'nextval%'-Check versagt daher bei IDENTITY.
    -- ================================================================
    FOR attributes IN
        SELECT
            c.column_name,
            c.column_default,
            c.udt_name,
            c.identity_generation   -- NULL | 'ALWAYS' | 'BY DEFAULT'
        FROM information_schema.columns c
        WHERE c.table_schema = mySchema::name
          AND c.table_name   = myTable::name
        ORDER BY c.ordinal_position
    LOOP
        -- Auto-Value-Erkennung: klassisches nextval() ODER IDENTITY-Spalte
        IF attributes.column_default LIKE 'nextval%'
           OR attributes.identity_generation IS NOT NULL
        THEN
            hasAutoValue := TRUE;
            -- Spalte wird NICHT in die Feldlisten aufgenommen
            -- (PKey hat immer einen auto-value, andere serial-Spalten auch nicht)

        ELSIF quote_ident(attributes.column_name) <> myPkey THEN
            -- Reguläre Nicht-PKey-Spalte → in alle Feldlisten aufnehmen
            fields       := fields       || ',' || quote_ident(attributes.column_name);
            newFields    := newFields    || ',new.' || quote_ident(attributes.column_name);
            oldFields    := oldFields    || ',old.' || quote_ident(attributes.column_name);
            updateFields := updateFields || ','
                                         || quote_ident(attributes.column_name)
                                         || '=new.' || quote_ident(attributes.column_name);
        END IF;
    END LOOP;

    -- Führende Kommas entfernen
    fields       := substring(fields,       2);
    newFields    := substring(newFields,    2);
    oldFields    := substring(oldFields,    2);
    updateFields := substring(updateFields, 2);

    -- Validierung: mindestens eine Auto-Value-Spalte muss existieren
    IF NOT hasAutoValue THEN
        RAISE EXCEPTION 'No sequence or identity column defined for table %.%', mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 7: Bereits versionierte Tabelle prüfen
    -- ================================================================
    PERFORM 1
    FROM versions.version_tables
    WHERE version_table_schema = mySchema
      AND version_table_name   = myTable;

    IF FOUND THEN
        RAISE EXCEPTION 'Table %.% is already initialized for versioning', mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 8: Objektnamen für Log-Tabelle, Sequences etc.
    -- ================================================================
    versionView     := format('%I.%I',        mySchema, myTable || '_version');
    versionLogTable := format('versions.%I',  mySchema || '_' || myTable || '_version_log');
    revisionSeq     := mySchema || '_' || myTable || '_revision_seq';
    pkeySeq         := mySchema || '_' || myTable || '_version_log_' || myPkeyRaw || '_seq';

    -- ================================================================
    -- SCHRITT 9: Log-Tabelle anlegen
    -- ================================================================
    EXECUTE format(
        $sql$
        CREATE TABLE %s (LIKE %I.%I);
        ALTER  TABLE %s OWNER TO versions;
        $sql$,
        versionLogTable,
        mySchema, myTable,
        versionLogTable
    );

    -- ================================================================
    -- SCHRITT 10: Sequences anlegen
    --   - Revision-Sequence: zählt Commits hoch (startet bei 1)
    --   - PKey-Sequence:     für neue Datensätze in der Log-Tabelle
    --                        (startet bei max(pkey)+1 aus der Quelltabelle)
    -- ================================================================
    EXECUTE format(
        $sql$
        CREATE SEQUENCE versions.%I
            INCREMENT 1 MINVALUE 1
            MAXVALUE 9223372036854775807
            START 1 CACHE 1;
        ALTER SEQUENCE versions.%I OWNER TO versions;

        CREATE SEQUENCE versions.%I
            INCREMENT 1 MINVALUE %s
            MAXVALUE 9223372036854775807
            START %s CACHE 1;
        ALTER SEQUENCE versions.%I OWNER TO versions;
        $sql$,
        revisionSeq,
        revisionSeq,
        pkeySeq,
        maxPkey,
        maxPkey + 1,
        pkeySeq
    );

    -- ================================================================
    -- SCHRITT 11: PKey-Default auf neue Sequence setzen
    --   DROP IDENTITY und SET DEFAULT müssen als separate Statements
    --   ausgeführt werden — PostgreSQL erlaubt keine Kombination beider
    --   Subcommands in einem einzigen ALTER COLUMN.
    -- ================================================================
    EXECUTE format(
        'ALTER TABLE %s ALTER COLUMN %I DROP IDENTITY IF EXISTS',
        versionLogTable, myPkeyRaw
    );
    EXECUTE format(
        'ALTER TABLE %s ALTER COLUMN %I SET DEFAULT nextval(''versions.%I'')',
        versionLogTable, myPkeyRaw, pkeySeq
    );

    -- ================================================================
    -- SCHRITT 12: Zusatzspalten für Versionierung hinzufügen
    -- ================================================================
    EXECUTE format(
        $sql$
        ALTER TABLE %s
            ADD COLUMN version_log_id bigserial,
            ADD COLUMN action         character varying,
            ADD COLUMN project        character varying DEFAULT current_user,
            ADD COLUMN systime        bigint
                       DEFAULT (extract(epoch FROM now()::TIMESTAMPTZ) * 1000)::bigint,
            ADD COLUMN revision       bigint,
            ADD COLUMN logmsg         text,
            ADD COLUMN commit         boolean DEFAULT FALSE;
        $sql$,
        versionLogTable
    );

    -- ================================================================
    -- SCHRITT 13: Primary Key Constraint & Indizes
    -- ================================================================
    EXECUTE format(
        $sql$
        ALTER TABLE %s
            ADD CONSTRAINT %I PRIMARY KEY (%I, project, systime, action);

        CREATE INDEX %I ON %s USING btree (version_log_id) WHERE NOT commit;
        CREATE INDEX %I ON %s USING btree (systime)        WHERE NOT commit;
        CREATE INDEX %I ON %s USING btree (project)        WHERE NOT commit;
        CREATE INDEX %I ON %s USING GIST  (%I)             WHERE NOT commit;
        $sql$,
        versionLogTable,
        myTable || '_pkey',
        myPkeyRaw,
        mySchema || '_' || myTable || '_version_log_id_idx',  versionLogTable,
        mySchema || '_' || myTable || '_systime_idx',         versionLogTable,
        mySchema || '_' || myTable || '_project_idx',         versionLogTable,
        mySchema || '_' || myTable || '_version_geo_idx',     versionLogTable, geomCol
    );

    -- ================================================================
    -- SCHRITT 14: Metadaten in versions.version_tables eintragen
    -- ================================================================
    INSERT INTO versions.version_tables (
        version_table_schema,
        version_table_name,
        version_view_schema,
        version_view_name,
        version_view_pkey,
        version_view_geometry_column
    ) VALUES (
        mySchema,
        myTable,
        mySchema,
        myTable || '_version',
        myPkeyRaw,
        geomCol
    );

    -- ================================================================
    -- SCHRITT 15: Version-View (aktueller Stand je User/Projekt)
    --
    --  Logik:
    --    UNION 1: Datensätze aus der Originaltabelle, die der aktuelle
    --             User noch NICHT bearbeitet hat (kein offener Log-Eintrag)
    --    UNION 2: Offene (uncommitted) Änderungen des aktuellen Users
    --             aus der Log-Tabelle (neuester Eintrag je PKey),
    --             ausgenommen gelöschte Datensätze
    -- ================================================================
    EXECUTE format(
        $sql$
        CREATE OR REPLACE VIEW %s AS

            -- Unveränderte Datensätze aus der Originaltabelle
            SELECT v.%I, %s
            FROM %I.%I v
            WHERE v.%I NOT IN (
                SELECT v_log.%I
                FROM %s v_log
                INNER JOIN (
                    SELECT %I,
                           max(version_log_id) AS version_log_id,
                           min(action)         AS action
                    FROM %s
                    WHERE NOT commit
                      AND project::name = current_user
                    GROUP BY %I
                ) latest ON v_log.version_log_id = latest.version_log_id
            )

            UNION ALL

            -- Offene Änderungen des aktuellen Users (kein delete)
            SELECT v_log.%I, %s
            FROM %s v_log
            INNER JOIN (
                SELECT %I,
                       max(version_log_id) AS version_log_id,
                       min(action)         AS action
                FROM %s
                WHERE NOT commit
                  AND project::name = current_user
                GROUP BY %I
            ) latest ON v_log.version_log_id = latest.version_log_id
            WHERE latest.action <> 'delete';
        $sql$,
        -- View-Name
        versionView,
        -- UNION 1 SELECT
        myPkeyRaw, fields,
        mySchema, myTable,
        myPkeyRaw,
        -- Subquery Ausschluss
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw,
        -- UNION 2 SELECT
        myPkeyRaw, fields,
        versionLogTable,
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw
    );

    -- Der View wird als versions-Role (SECURITY DEFINER) erstellt und gehört
    -- daher zunächst versions. Wir übertragen den Owner explizit auf session_user
    -- (= den aufrufenden User), damit:
    --   a) current_user im View dynamisch den abfragenden User zurückgibt
    --   b) der aufrufende User später DROP/ALTER auf dem View ausführen kann
    --      (z.B. via pgvsalter oder pgvsdrop)
    EXECUTE format('ALTER VIEW %s OWNER TO %I', versionView, session_user);
    -- View Owner = session_user damit current_user im View korrekt ist
    EXECUTE format('ALTER VIEW %s OWNER TO %I', versionView, session_user);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO versions', versionView);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO PUBLIC',   versionView);
    EXECUTE format('GRANT ALL PRIVILEGES ON %I.%I TO versions', mySchema, myTable);

    -- ================================================================
    -- SCHRITT 16: Zeitbasierter View (historische Auswertung)
    --
    --  Zeigt für jeden versionierten Datensatz Gültigkeitszeitraum:
    --    start_time = Zeitpunkt des insert/update
    --    end_time   = Zeitpunkt des delete (oder 9999 falls noch aktiv)
    -- ================================================================
    EXECUTE format(
        $sql$
        CREATE OR REPLACE VIEW %s_time AS
            SELECT
                row_number() OVER ()                                    AS rownum,
                to_timestamp(v1.systime / 1000.0)::TIMESTAMP WITHOUT TIME ZONE
                                                                        AS start_time,
                CASE
                    WHEN v2.systime IS NULL
                    THEN '9999-01-01 00:00:00'::TIMESTAMP WITHOUT TIME ZONE
                    ELSE to_timestamp(v2.systime / 1000.0)::TIMESTAMP WITHOUT TIME ZONE
                END                                                     AS end_time,
                v1.*
            FROM %s v1
            LEFT JOIN %s v2
                   ON v2.%I    = v1.%I
                  AND v2.action    = 'delete'
                  AND v1.revision <> v2.revision
            WHERE v1.action IN ('insert', 'update')
              AND v1.commit = TRUE;
        $sql$,
        versionView,
        versionLogTable,
        versionLogTable,
        myPkeyRaw, myPkeyRaw
    );

    -- _time View ebenfalls dem aufrufenden User übergeben.
    EXECUTE format('ALTER VIEW %s_time OWNER TO %I', versionView, session_user);
    EXECUTE format('ALTER VIEW %s_time OWNER TO %I', versionView, session_user);
    EXECUTE format('GRANT SELECT ON %s_time TO versions', versionView);
    EXECUTE format('GRANT SELECT ON %s_time TO PUBLIC',   versionView);

    -- ================================================================
    -- SCHRITT 17: INSTEAD OF Trigger auf dem Version-View
    -- ================================================================
    EXECUTE format(
        $sql$
        CREATE TRIGGER pgvs_version_record_trigger
            INSTEAD OF INSERT OR UPDATE OR DELETE ON %s
            FOR EACH ROW EXECUTE PROCEDURE versions.pgvs_version_record();
        $sql$,
        versionView
    );

    -- ================================================================
    -- SCHRITT 18: Initialdaten in Log-Tabelle übernehmen (Revision 0)
    -- ================================================================
    EXECUTE format(
        $sql$
        INSERT INTO %s (%I, %s, action, revision, logmsg, commit)
        OVERRIDING SYSTEM VALUE
        SELECT         %I, %s, 'insert', 0, 'initial commit revision 0', TRUE
        FROM %I.%I;
        $sql$,
        versionLogTable,
        myPkeyRaw, fields,
        myPkeyRaw, fields,
        mySchema,  myTable
    );

    -- ================================================================
    -- SCHRITT 19: Log-Nachricht und Tag für Revision 0 eintragen
    -- ================================================================
    INSERT INTO versions.version_tables_logmsg (version_table_id, revision, logmsg)
    SELECT version_table_id, 0, 'initial commit revision 0'
    FROM versions.version_tables
    WHERE version_table_schema = mySchema
      AND version_table_name   = myTable;

    INSERT INTO versions.version_tags (version_table_id, revision, tag_text)
    SELECT version_table_id, 0, 'initial commit revision 0'
    FROM versions.version_tables
    WHERE version_table_schema = mySchema
      AND version_table_name   = myTable;

    RETURN TRUE;

END;
$$;

ALTER FUNCTION versions.pgvsinit(character varying) OWNER TO versions;


-- ============================================================
-- pgvslogview
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvslogview(
    _param1 character varying)
    RETURNS SETOF versions.logview
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
    ROWS 1000
AS $$
DECLARE
    inTable         ALIAS FOR $1;
    mySchema        TEXT;
    myTable         TEXT;
    pos             INTEGER;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    -- ================================================================
    -- SCHRITT 2: Log-Einträge zurückgeben
    --
    --  FIX: Original mixte format() mit %1$s/%2$s-Positionsparametern
    --       und einfachen Hochkommas im String — unlesbar und fehler-
    --       anfällig. Ersetzt durch sauberes format() mit %L.
    --
    --  FIX: Die versionLogTable-Variable wurde berechnet aber nie
    --       verwendet — entfernt.
    --
    --  FIX: FOR logs IN EXECUTE ... LOOP RETURN NEXT logs END LOOP
    --       ist unnötig umständlich. RETURN QUERY EXECUTE gibt alle
    --       Zeilen direkt zurück ohne explizite Schleife.
    --
    --  FIX: to_timestamp() ohne Alias — Spaltenname im Rückgabetyp
    --       versions.logview muss übereinstimmen. Alias ergänzt.
    -- ================================================================
    RETURN QUERY EXECUTE format(
        $sql$
        SELECT
            logt.revision::bigint,
            to_timestamp(logt.systime / 1000.0)::TIMESTAMP WITHOUT TIME ZONE AS log_time,
            logt.logmsg::text,
            logt.project::text
        FROM versions.version_tables AS vt
        LEFT JOIN versions.version_tables_logmsg AS logt
               ON vt.version_table_id = logt.version_table_id
        WHERE vt.version_table_schema = %L
          AND vt.version_table_name   = %L
        ORDER BY logt.revision DESC
        $sql$,
        mySchema,
        myTable
    );
END;
$$;

ALTER FUNCTION versions.pgvslogview(character varying) OWNER TO versions;


-- ============================================================
-- pgvsmerge
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvsmerge(
    "inTable"       character varying,
    "targetGid"     integer,
    "targetProject" character varying)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    mySchema        TEXT;
    myTable         TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    myPkey          TEXT;
    versionLogTable TEXT;

    sourceProject   TEXT;
    cols            TEXT;
    myTimestamp     BIGINT;
    conflictCheck   record;
    merged          BOOLEAN := FALSE;
    pos             INTEGER;
BEGIN
    sourceProject := current_user;

    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos("inTable", '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := "inTable";
    ELSE
        mySchema := substr("inTable", 1, pos - 1);
        myTable  := substr("inTable", pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey("inTable");
    myPkeyRaw := myPkeyRec.pkey_column;
    myPkey    := quote_ident(myPkeyRaw);

    -- ================================================================
    -- SCHRITT 3: Spaltenliste für späteres INSERT ermitteln
    --
    --  FIX: Original verwendete EXECUTE ... USING für diese Abfrage,
    --       was korrekt war. Beibehalten, aber identity_generation-
    --       Spalten ausschliessen damit der INSERT in die Log-Tabelle
    --       nicht an IDENTITY-Constraints scheitert.
    -- ================================================================
    SELECT array_to_string(
               array_agg(quote_ident(column_name::name) ORDER BY ordinal_position),
               ','
           )
    INTO cols
    FROM information_schema.columns
    WHERE table_schema        = mySchema::name
      AND table_name          = myTable::name
      AND column_default      NOT LIKE 'nextval%'
      AND identity_generation IS NULL;

    -- ================================================================
    -- SCHRITT 4: Timestamp einmalig setzen
    --
    --  FIX: round() ist für BIGINT unnötig — extract()*1000 liefert
    --       bereits einen ganzzahligen Wert wenn als BIGINT gecastet.
    -- ================================================================
    myTimestamp := (extract(epoch FROM now()::TIMESTAMPTZ) * 1000)::BIGINT;

    -- ================================================================
    -- SCHRITT 5: Konfliktprüfung
    --
    --  Prüft ob der Zieldatensatz (targetGid) im targetProject
    --  uncommitted ist UND ob andere User denselben Datensatz
    --  inzwischen committed haben (Konflikt).
    --
    --  FIX: targetProject und targetGid wurden per Stringkonkatenation
    --       eingebettet — SQL-Injection-Risiko. Ersetzt durch %L/%s
    --       in format().
    --
    --  FIX: Original hatte kein b.max in der SELECT-Liste der b-CTE,
    --       aber referenzierte conflictCheck.conflict_version_log_id
    --       im RAISE NOTICE. Das würde einen Fehler geben. Korrigiert.
    -- ================================================================
    FOR conflictCheck IN EXECUTE format(
        $sql$
        SELECT
            a.%I                    AS objectkey,
            a.systime               AS mysystime,
            a.project               AS myuser,
            b.systime               AS conflict_systime,
            b.project               AS conflict_user,
            b.max_version_log_id    AS conflict_version_log_id
        FROM (
            SELECT %I,
                   max(systime)        AS systime,
                   max(version_log_id) AS max_version_log_id,
                   project
            FROM %s
            WHERE project    = %L
              AND NOT commit
              AND %I         = %s
            GROUP BY %I, project
        ) AS a
        INNER JOIN (
            SELECT %I,
                   max(systime)        AS systime,
                   max(version_log_id) AS max_version_log_id,
                   project
            FROM %s
            WHERE commit
              AND project <> %L
            GROUP BY %I, project
        ) AS b ON a.%I = b.%I
              AND a.%I = %s
        WHERE a.systime < b.systime
        $sql$,
        -- SELECT objectkey
        myPkeyRaw,
        -- a CTE
        myPkeyRaw,
        versionLogTable,
        "targetProject",
        myPkeyRaw, "targetGid",
        myPkeyRaw,
        -- b CTE
        myPkeyRaw,
        versionLogTable,
        "targetProject",
        myPkeyRaw,
        -- JOIN + WHERE
        myPkeyRaw, myPkeyRaw,
        myPkeyRaw, "targetGid"
    )
    LOOP
        RAISE NOTICE 'objectkey=% mysystime=% myuser=% conflict_systime=% conflict_user=% conflict_version_log_id=%',
            conflictCheck.objectkey,
            conflictCheck.mysystime,
            conflictCheck.myuser,
            conflictCheck.conflict_systime,
            conflictCheck.conflict_user,
            conflictCheck.conflict_version_log_id;

        -- ============================================================
        -- SCHRITT 6: Merge — Änderungen des targetProject auf den
        --            neuesten Stand bringen
        --
        --  Kopiert den aktuellsten Log-Eintrag des targetGid/targetProject
        --  als neuen Eintrag mit aktuellem Timestamp in die Log-Tabelle.
        --  Dadurch wird die Änderung auf den neuesten Systemzeitpunkt
        --  «rebased» und kann danach konfliktfrei committed werden.
        -- ============================================================
        EXECUTE format(
            $sql$
            INSERT INTO %s (%s, action, project, systime)
            SELECT %s, action, %L AS project, %s AS systime
            FROM %s AS v
            INNER JOIN (
                SELECT max(systime) AS systime
                FROM %s
                WHERE project = %L
                  AND %I      = %s
                GROUP BY %I
            ) AS foo ON v.systime = foo.systime
            WHERE v.%I = %s
            $sql$,
            versionLogTable, cols,
            cols,
            "targetProject",
            myTimestamp,
            versionLogTable,
            versionLogTable,
            "targetProject",
            myPkeyRaw, "targetGid",
            myPkeyRaw,
            myPkeyRaw, "targetGid"
        );

        merged := TRUE;
    END LOOP;

    -- ================================================================
    -- SCHRITT 7: Alte uncommitted Einträge des sourceProject löschen
    --
    --  Nur wenn sourceProject <> targetProject (d.h. ein anderer User
    --  führt den Merge durch). Löscht veraltete Log-Einträge die vor
    --  dem Merge-Timestamp liegen.
    --
    --  FIX: sourceProject und myTimestamp per format(%L/%s) statt
    --       Stringkonkatenation.
    -- ================================================================
    IF sourceProject <> "targetProject" THEN
        EXECUTE format(
            $sql$
            DELETE FROM %s
            WHERE %I         = %s
              AND project     = %L
              AND NOT commit
              AND systime     < %s
            $sql$,
            versionLogTable,
            myPkeyRaw, "targetGid",
            sourceProject,
            myTimestamp
        );
    END IF;

    RETURN TRUE;
END;
$$;

ALTER FUNCTION versions.pgvsmerge(character varying,integer,character varying) OWNER TO versions;


-- ============================================================
-- pgvsrevert
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvsrevert(
    _param1 character varying)
    RETURNS integer
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    inTable         ALIAS FOR $1;
    pos             INTEGER;
    mySchema        TEXT;
    myTable         TEXT;
    versionLogTable TEXT;
    revision        INTEGER;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Existenzprüfung Originaltabelle
    -- ================================================================
    PERFORM 1
    FROM information_schema.tables
    WHERE table_schema = mySchema::name
      AND table_name   = myTable::name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Table %.% does not exist', mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 3: Existenzprüfung Log-Tabelle
    -- ================================================================
    PERFORM 1
    FROM information_schema.tables
    WHERE table_schema = 'versions'
      AND table_name   = (mySchema || '_' || myTable || '_version_log')::name;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Log table for %.% does not exist — table may not be initialized for versioning',
            mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 4: Aktuelle Revision ermitteln
    --
    --  FIX: EXECUTE '...' INTO var für eine einfache Aggregatabfrage
    --       ohne dynamische Identifier ist unnötig. Da versionLogTable
    --       bereits einen sicheren Bezeichner enthält, bleibt EXECUTE
    --       nötig — aber sauber via format().
    -- ================================================================
    EXECUTE format(
        'SELECT max(revision) FROM %s', versionLogTable
    ) INTO revision;

    -- ================================================================
    -- SCHRITT 5: Uncommitted Änderungen des aktuellen Users löschen
    --
    --  FIX: project::name = current_user statt project = current_user
    --       für konsistenten Typvergleich.
    --  FIX: Nicht mehr benötigte Variablen (versionView, versionTable,
    --       geomCol, geomDIM, geomSRID, geomType, testRec, testTab)
    --       vollständig entfernt — waren alle deklariert aber nie
    --       sinnvoll verwendet.
    -- ================================================================
    EXECUTE format(
        $sql$
        DELETE FROM %s
        WHERE project::name = current_user
          AND NOT commit
        $sql$,
        versionLogTable
    );

    RETURN revision;
END;
$$;

ALTER FUNCTION versions.pgvsrevert(character varying) OWNER TO versions;


-- ============================================================
-- pgvsrollback
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvsrollback(
    _param1 character varying,
    _param2 integer)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    inTable         ALIAS FOR $1;
    myRevision      ALIAS FOR $2;
    pos             INTEGER;
    mySchema        TEXT;
    myTable         TEXT;
    versionLogTable TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    myPkey          TEXT;
    attributes      record;
    fields          TEXT := '';
    myInsertFields  TEXT := '';
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey(inTable);
    myPkeyRaw := myPkeyRec.pkey_column;
    myPkey    := quote_ident(myPkeyRaw);

    -- ================================================================
    -- SCHRITT 3: Feldlisten aufbauen
    --
    --  Alle Spalten der Originaltabelle ausser den internen
    --  Versionierungsspalten werden aufgenommen.
    --
    --  FIX: identity_generation-Spalten (IDENTITY PKey) werden in
    --       myInsertFields aufgenommen — der INSERT verwendet später
    --       OVERRIDING SYSTEM VALUE.
    -- ================================================================
    FOR attributes IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema = mySchema::name
          AND table_name   = myTable::name
        ORDER BY ordinal_position
    LOOP
        IF attributes.column_name NOT IN
            ('action', 'project', 'systime', 'revision', 'logmsg', 'commit')
        THEN
            fields         := fields         || ',v.' || quote_ident(attributes.column_name);
            myInsertFields := myInsertFields || ','   || quote_ident(attributes.column_name);
        END IF;
    END LOOP;

    fields         := substring(fields,         2);
    myInsertFields := substring(myInsertFields, 2);

    -- ================================================================
    -- SCHRITT 4: Uncommitted Änderungen des aktuellen Users zurücksetzen
    -- ================================================================
    PERFORM versions.pgvsrevert(mySchema || '.' || myTable);

    -- ================================================================
    -- SCHRITT 5: Rollback-Einträge in Log-Tabelle einfügen
    --
    --  Logik (zwei Teile via UNION):
    --
    --  TEIL 1 — «Neu hinzugekommen nach myRevision» → delete einfügen
    --    Datensätze die erst NACH myRevision erstmals aufgetaucht sind
    --    (in revision > myRevision aber NICHT in revision <= myRevision)
    --    müssen gelöscht werden → action = 'delete'
    --    Der neueste Log-Eintrag dieser PKs wird als delete-Eintrag
    --    in den uncommitted Bereich des aktuellen Users kopiert.
    --
    --  TEIL 2 — «Vorhanden in myRevision UND danach geändert» → restore
    --    Datensätze die in revision <= myRevision existierten UND
    --    nach myRevision geändert wurden (Schnittmenge).
    --    Der neueste committed Eintrag bis myRevision wird als neuer
    --    uncommitted Eintrag kopiert — stellt den alten Zustand wieder her.
    --
    --  FIX: Auskommentierte format()-Variante im Original war fast
    --       korrekt aber unvollständig. Die aktive Variante verwendete
    --       reine Stringkonkatenation. Beides ersetzt durch format()
    --       mit %I/%s.
    --
    --  FIX: UNION → UNION ALL, da die beiden Teilmengen per Konstruktion
    --       disjunkt sind (TEIL 1 enthält PKs die in revision <= myRevision
    --       nicht existieren, TEIL 2 enthält nur PKs die darin existieren).
    -- ================================================================
    EXECUTE format(
        $sql$
        INSERT INTO %s (%s, action)
        OVERRIDING SYSTEM VALUE

        -- TEIL 1: Nach myRevision neu hinzugekommene Datensätze → löschen
        SELECT %s, 'delete' AS action
        FROM %s AS v
        INNER JOIN (
            SELECT v.%I, max(v.version_log_id) AS version_log_id
            FROM %s AS v
            INNER JOIN (
                -- PKs die NUR in revision > myRevision existieren
                SELECT %I FROM %s WHERE revision > %s
                EXCEPT
                SELECT %I FROM %s WHERE revision <= %s
            ) AS new_only ON v.%I = new_only.%I
            GROUP BY v.%I
        ) AS foo ON v.version_log_id = foo.version_log_id

        UNION ALL

        -- TEIL 2: Vor myRevision existierende und danach geänderte → zurücksetzen
        SELECT %s, v.action
        FROM %s AS v
        INNER JOIN (
            SELECT v.%I, max(v.version_log_id) AS version_log_id
            FROM %s AS v
            INNER JOIN (
                -- PKs die in revision > myRevision geändert wurden
                -- UND bereits in revision <= myRevision existierten
                SELECT %I FROM %s WHERE revision > %s
                EXCEPT (
                    SELECT %I FROM %s WHERE revision > %s
                    EXCEPT
                    SELECT %I FROM %s WHERE revision <= %s
                )
            ) AS changed ON v.%I = changed.%I
            WHERE v.revision <= %s
            GROUP BY v.%I
        ) AS foo ON v.version_log_id = foo.version_log_id
        $sql$,
        -- INSERT header
        versionLogTable, myInsertFields,
        -- TEIL 1 SELECT
        fields,
        versionLogTable,
        -- TEIL 1 inner join subquery
        myPkeyRaw,
        versionLogTable,
        -- TEIL 1 EXCEPT subquery
        myPkeyRaw, versionLogTable, myRevision,
        myPkeyRaw, versionLogTable, myRevision,
        -- TEIL 1 join condition + group by
        myPkeyRaw, myPkeyRaw,
        myPkeyRaw,
        -- TEIL 2 SELECT
        fields,
        versionLogTable,
        -- TEIL 2 inner join subquery
        myPkeyRaw,
        versionLogTable,
        -- TEIL 2 EXCEPT subquery
        myPkeyRaw, versionLogTable, myRevision,
        myPkeyRaw, versionLogTable, myRevision,
        myPkeyRaw, versionLogTable, myRevision,
        -- TEIL 2 join condition + where + group by
        myPkeyRaw, myPkeyRaw,
        myRevision,
        myPkeyRaw
    );

    RETURN TRUE;
END;
$$;

ALTER FUNCTION versions.pgvsrollback(character varying,integer) OWNER TO versions;


-- ============================================================
-- pgvsupdatecheck
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvsupdatecheck(
    _param1 character varying)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    inRevision  ALIAS FOR $1;
    inMajor     INTEGER;
    inMinor     INTEGER;
    aktMajor    INTEGER;
    aktMinor    INTEGER;
    aktRevision TEXT;
BEGIN
    -- ================================================================
    -- Versions-Strings parsen und vergleichen
    --
    --  Format erwartet: 'X.Y' (z.B. '1.7')
    --
    --  FIX: to_number(substr(...), '9') ist fehleranfällig — wenn der
    --       String kein gültiges Format hat gibt to_number einen Fehler.
    --       Ersetzt durch split_part() + CAST, robuster und lesbarer.
    --
    --  FIX: versions.pgvsrevision() wurde zweimal aufgerufen — einmal
    --       für Major, einmal für Minor. Jetzt einmal in aktRevision
    --       gespeichert.
    --
    --  FIX: EXECUTE 'select versions._update07()' für einen Funktions-
    --       aufruf ohne dynamische Identifier ist unnötig — direkter
    --       Aufruf via PERFORM.
    --
    --  FIX: RETURN revision am Ende war toter Code — revision ist nicht
    --       deklariert und wird nach dem IF/ELSE nie erreicht. Entfernt.
    -- ================================================================
    aktRevision := versions.pgvsrevision();

    inMajor  := split_part(inRevision,  '.', 1)::INTEGER;
    inMinor  := split_part(inRevision,  '.', 2)::INTEGER;
    aktMajor := split_part(aktRevision, '.', 1)::INTEGER;
    aktMinor := split_part(aktRevision, '.', 2)::INTEGER;

    IF aktMinor >= 7 AND inMinor < 7 THEN
        PERFORM versions._update07();
        RETURN FALSE;
    ELSE
        RETURN TRUE;
    END IF;
END;
$$;

ALTER FUNCTION versions.pgvsupdatecheck(character varying) OWNER TO versions;


-- ============================================================
-- pgvscheckout (mit extent-Filter)
-- ============================================================

CREATE OR REPLACE FUNCTION versions.pgvscheckout(
    _in_table anyelement,
    revision  bigint,
    extent    text)
    RETURNS SETOF anyelement
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
    ROWS 1000
AS $$
DECLARE
    mySchema        TEXT;
    myTable         TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    versionLogTable TEXT;
    attributes      record;
    fields          TEXT := '';
    pos             INTEGER;
    tableType       TEXT;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen aus anyelement-Typ ableiten
    -- ================================================================
    tableType := replace(pg_typeof(_in_table)::TEXT, '"', '');
    pos       := strpos(tableType, '.');

    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := tableType;
    ELSE
        mySchema := substr(tableType, 1, pos - 1);
        myTable  := substr(tableType, pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey(tableType);
    myPkeyRaw := myPkeyRec.pkey_column;

    -- ================================================================
    -- SCHRITT 3: Feldliste aufbauen
    -- ================================================================
    FOR attributes IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema        = mySchema::name
          AND table_name          = myTable::name
          AND column_name         NOT IN ('action','project','systime',
                                          'revision','logmsg','commit')
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
        ORDER BY ordinal_position
    LOOP
        fields := fields || ',v.' || quote_ident(attributes.column_name);
    END LOOP;

    fields := substring(fields, 2);

    -- ================================================================
    -- SCHRITT 4: Historischen Stand per Revision und Extent zurückgeben
    --
    --  Der extent-Parameter erlaubt eine räumliche Einschränkung
    --  des Ergebnisses (z.B. Bounding Box als WKT oder ST_MakeEnvelope).
    -- ================================================================
    RETURN QUERY EXECUTE format(
        $sql$
        WITH summary AS (
            SELECT
                row_number() OVER (
                    PARTITION BY %I
                    ORDER BY systime DESC
                ) AS rk,
                *
            FROM %s
            WHERE commit    = TRUE
              AND revision <= %s
        )
        SELECT %s
        FROM summary AS v
        WHERE %s
          AND rk = 1
          AND action <> 'delete'
        $sql$,
        myPkeyRaw,
        versionLogTable,
        revision,
        fields,
        extent
    );
END;
$$;

ALTER FUNCTION versions.pgvscheckout(anyelement,bigint,text) OWNER TO versions;



-- ============================================================
-- pgvsalter + Hilfsfunktionen
-- ============================================================
-- ================================================================
-- Hilfsfunktion: synchronisiert Log-Tabelle, erstellt Views und
-- Trigger neu. Läuft als versions (SECURITY DEFINER) — hat Rechte
-- auf Log-Tabelle und versions-Schema.
-- ================================================================
CREATE OR REPLACE FUNCTION versions._pgvsalter_sync(
    _schema         text,
    _table          text,
    _ddl_action     text,
    _col_name       text,
    _col_new_name   text,
    _col_type       text)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    versionView     TEXT;
    versionLogTable TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    attributes      record;
    fields          TEXT := '';
BEGIN
    versionView     := format('%I.%I',       _schema, _table || '_version');
    versionLogTable := format('versions.%I', _schema || '_' || _table || '_version_log');

    -- ----------------------------------------------------------------
    -- Log-Tabelle synchronisieren
    -- ----------------------------------------------------------------
    IF _ddl_action = 'ADD' THEN
        EXECUTE format(
            'ALTER TABLE %s ADD COLUMN IF NOT EXISTS %I %s',
            versionLogTable,
            _col_name,
            (SELECT udt_name
             FROM information_schema.columns
             WHERE table_schema = _schema::name
               AND table_name   = _table::name
               AND column_name  = _col_name::name)
        );
        RAISE NOTICE 'Spalte % zur Log-Tabelle hinzugefügt (historische Einträge = NULL).', _col_name;

    ELSIF _ddl_action = 'DROP' THEN
        SELECT * INTO myPkeyRec FROM versions._primarykey(_schema || '.' || _table);
        IF lower(myPkeyRec.pkey_column) = lower(_col_name) THEN
            RAISE EXCEPTION
                'Cannot drop primary key column % — this would break versioning.', _col_name;
        END IF;
        EXECUTE format(
            'ALTER TABLE %s DROP COLUMN IF EXISTS %I CASCADE',
            versionLogTable, _col_name
        );
        RAISE NOTICE 'Spalte % aus Log-Tabelle entfernt.', _col_name;

    ELSIF _ddl_action = 'ALTER_TYPE' THEN
        EXECUTE format(
            'ALTER TABLE %s ALTER COLUMN %I TYPE %s USING %I::%s',
            versionLogTable, _col_name, _col_type, _col_name, _col_type
        );
        RAISE NOTICE 'Typ von % in Log-Tabelle geändert auf %.', _col_name, _col_type;

    ELSIF _ddl_action = 'RENAME' THEN
        EXECUTE format(
            'ALTER TABLE %s RENAME COLUMN %I TO %I',
            versionLogTable, _col_name, _col_new_name
        );
        RAISE NOTICE 'Spalte % in Log-Tabelle umbenannt zu %.', _col_name, _col_new_name;
    END IF;

    -- ----------------------------------------------------------------
    -- Feldliste und PKey neu aufbauen
    -- ----------------------------------------------------------------
    SELECT * INTO myPkeyRec FROM versions._primarykey(_schema || '.' || _table);
    myPkeyRaw := myPkeyRec.pkey_column;

    FOR attributes IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema        = _schema::name
          AND table_name          = _table::name
          AND column_name         NOT IN ('action','project','systime',
                                          'revision','logmsg','commit')
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
        ORDER BY ordinal_position
    LOOP
        fields := fields || ',' || quote_ident(attributes.column_name);
    END LOOP;
    fields := substring(fields, 2);

    -- ----------------------------------------------------------------
    -- Version-View neu erstellen
    -- ----------------------------------------------------------------
    EXECUTE format(
        $sql$
        CREATE OR REPLACE VIEW %s AS
            SELECT v.%I, %s
            FROM %I.%I v
            WHERE v.%I NOT IN (
                SELECT v_log.%I
                FROM %s v_log
                INNER JOIN (
                    SELECT %I,
                           max(version_log_id) AS version_log_id,
                           min(action)         AS action
                    FROM %s
                    WHERE NOT commit
                      AND project::name = current_user
                    GROUP BY %I
                ) latest ON v_log.version_log_id = latest.version_log_id
            )
            UNION ALL
            SELECT v_log.%I, %s
            FROM %s v_log
            INNER JOIN (
                SELECT %I,
                       max(version_log_id) AS version_log_id,
                       min(action)         AS action
                FROM %s
                WHERE NOT commit
                  AND project::name = current_user
                GROUP BY %I
            ) latest ON v_log.version_log_id = latest.version_log_id
            WHERE latest.action <> 'delete'
        $sql$,
        versionView,
        myPkeyRaw, fields,
        _schema, _table,
        myPkeyRaw,
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw, versionLogTable, myPkeyRaw,
        myPkeyRaw, fields,
        versionLogTable,
        myPkeyRaw, versionLogTable, myPkeyRaw
    );

    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO versions', versionView);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO PUBLIC',   versionView);

    -- ----------------------------------------------------------------
    -- _time View neu erstellen
    -- ----------------------------------------------------------------
    EXECUTE format(
        $sql$
        CREATE OR REPLACE VIEW %s_time AS
            SELECT
                row_number() OVER ()                                        AS rownum,
                to_timestamp(v1.systime / 1000.0)::TIMESTAMP WITHOUT TIME ZONE
                                                                            AS start_time,
                CASE
                    WHEN v2.systime IS NULL
                    THEN '9999-01-01 00:00:00'::TIMESTAMP WITHOUT TIME ZONE
                    ELSE to_timestamp(v2.systime / 1000.0)::TIMESTAMP WITHOUT TIME ZONE
                END                                                         AS end_time,
                v1.*
            FROM %s v1
            LEFT JOIN %s v2
                   ON v2.%I       = v1.%I
                  AND v2.action   = 'delete'
                  AND v1.revision <> v2.revision
            WHERE v1.action IN ('insert', 'update')
              AND v1.commit = TRUE
        $sql$,
        versionView,
        versionLogTable, versionLogTable,
        myPkeyRaw, myPkeyRaw
    );

    EXECUTE format('ALTER VIEW %s_time OWNER TO %I', versionView, session_user);
    EXECUTE format('GRANT SELECT ON %s_time TO versions', versionView);
    EXECUTE format('GRANT SELECT ON %s_time TO PUBLIC',   versionView);

    -- ----------------------------------------------------------------
    -- Trigger neu anlegen
    -- ----------------------------------------------------------------
    EXECUTE format(
        $sql$
        CREATE TRIGGER pgvs_version_record_trigger
            INSTEAD OF INSERT OR UPDATE OR DELETE ON %s
            FOR EACH ROW EXECUTE PROCEDURE versions.pgvs_version_record()
        $sql$,
        versionView
    );

    -- ----------------------------------------------------------------
    -- Schemaänderung protokollieren
    -- ----------------------------------------------------------------
    INSERT INTO versions.version_tables_logmsg (version_table_id, revision, logmsg)
    SELECT version_table_id,
           nextval(format('versions.%I', _schema || '_' || _table || '_revision_seq')),
           format('Schema change: %s %s', _ddl_action, coalesce(_col_name, ''))
    FROM versions.version_tables
    WHERE version_table_schema = _schema::name
      AND version_table_name   = _table::name;

END;
$$;

ALTER FUNCTION versions._pgvsalter_sync(text,text,text,text,text,text)
    OWNER TO versions;
ALTER FUNCTION versions._pgvsalter_sync(text,text,text,text,text,text)
    SET search_path = pg_catalog, public, versions;
GRANT EXECUTE ON FUNCTION versions._pgvsalter_sync(text,text,text,text,text,text)
    TO PUBLIC;


-- ================================================================
-- Hauptfunktion: SECURITY INVOKER
-- Läuft als der aufrufende User — hat Owner-Rechte auf Originaltabelle
-- und Version-Views. Delegiert Log/View/Trigger-Sync an _pgvsalter_sync.
-- ================================================================
CREATE OR REPLACE FUNCTION versions.pgvsalter(
    _param1 character varying,
    _param2 character varying)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY INVOKER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    inTable         ALIAS FOR $1;
    ddlStatement    ALIAS FOR $2;

    pos             INTEGER;
    mySchema        TEXT;
    myTable         TEXT;
    versionView     TEXT;
    versionLogTable TEXT;
    hasUncommitted  BOOLEAN;

    ddlUpper        TEXT;
    colName         TEXT;
    colNewName      TEXT;
    colType         TEXT;
    ddlAction       TEXT;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos(inTable, '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := inTable;
    ELSE
        mySchema := substr(inTable, 1, pos - 1);
        myTable  := substr(inTable, pos + 1);
    END IF;

    versionView     := format('%I.%I',       mySchema, myTable || '_version');
    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Versionierung aktiv?
    -- ================================================================
    PERFORM 1
    FROM versions.version_tables
    WHERE version_table_schema = mySchema::name
      AND version_table_name   = myTable::name;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Table %.% is not initialized for versioning. Run pgvsinit() first.',
            mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 3: Keine uncommitted Änderungen erlaubt
    -- ================================================================
    EXECUTE format(
        'SELECT EXISTS (SELECT 1 FROM %s WHERE NOT commit)',
        versionLogTable
    ) INTO hasUncommitted;

    IF hasUncommitted THEN
        RAISE EXCEPTION
            'Table %.% has uncommitted changes. '
            'Commit or revert all changes before altering the schema.',
            mySchema, myTable;
    END IF;

    -- ================================================================
    -- SCHRITT 4: DDL-Statement parsen
    -- ================================================================
    ddlUpper := upper(trim(ddlStatement));

    IF ddlUpper LIKE 'ADD COLUMN%' THEN
        ddlAction := 'ADD';
        colName := lower(trim(
            regexp_replace(
                substr(ddlStatement, strpos(ddlUpper, 'ADD COLUMN') + 11),
                '\s+.*$', '', 'g'
            )
        ));

    ELSIF ddlUpper LIKE 'DROP COLUMN%' THEN
        ddlAction := 'DROP';
        colName := lower(trim(
            regexp_replace(
                regexp_replace(
                    substr(ddlStatement, strpos(ddlUpper, 'DROP COLUMN') + 12),
                    '\s+(CASCADE|RESTRICT).*$', '', 'gi'
                ),
                '\s+.*$', '', 'g'
            )
        ));

    ELSIF ddlUpper LIKE 'ALTER COLUMN%' AND ddlUpper LIKE '%TYPE%' THEN
        ddlAction := 'ALTER_TYPE';
        colName := lower(trim(
            regexp_replace(
                substr(ddlStatement, strpos(ddlUpper, 'ALTER COLUMN') + 13),
                '\s+TYPE.*$', '', 'gi'
            )
        ));
        colType := trim(
            regexp_replace(
                regexp_replace(
                    substr(ddlStatement, strpos(ddlUpper, ' TYPE ') + 6),
                    '\s+USING\s+.*$', '', 'gi'
                ),
                '^\s+|\s+$', '', 'g'
            )
        );

    ELSIF ddlUpper LIKE 'RENAME COLUMN%' THEN
        ddlAction := 'RENAME';
        colName := lower(trim(
            regexp_replace(
                substr(ddlStatement, strpos(ddlUpper, 'RENAME COLUMN') + 14),
                '\s+TO\s+.*$', '', 'gi'
            )
        ));
        colNewName := lower(trim(
            substr(ddlStatement, strpos(ddlUpper, ' TO ') + 4)
        ));

    ELSE
        RAISE EXCEPTION
            'Unsupported DDL: %. '
            'Supported: ADD COLUMN, DROP COLUMN, ALTER COLUMN TYPE, RENAME COLUMN.',
            ddlStatement;
    END IF;

    RAISE NOTICE 'pgvsalter: action=%, column=%, table=%.%',
        ddlAction, coalesce(colName, colNewName), mySchema, myTable;

    -- ================================================================
    -- SCHRITT 5: Trigger entfernen
    -- Läuft als aufrufender User (INVOKER) — Owner der Views.
    -- ================================================================
    EXECUTE format(
        'DROP TRIGGER IF EXISTS pgvs_version_record_trigger ON %s',
        versionView
    );

    -- ================================================================
    -- SCHRITT 6: Views entfernen
    -- Läuft als aufrufender User (INVOKER) — Owner der Views.
    -- DROP VIEW vor ALTER TABLE verhindert Abhängigkeitsfehler.
    -- ================================================================
    EXECUTE format('DROP VIEW IF EXISTS %s',      versionView);
    EXECUTE format('DROP VIEW IF EXISTS %s_time', versionView);

    RAISE NOTICE 'Trigger und Views temporär entfernt.';

    -- ================================================================
    -- SCHRITT 7: DDL auf Originaltabelle
    -- Läuft als aufrufender User (INVOKER) — Owner der Tabelle.
    -- ================================================================
    EXECUTE format('ALTER TABLE %I.%I %s', mySchema, myTable, ddlStatement);

    RAISE NOTICE 'DDL auf Originaltabelle ausgeführt.';

    -- ================================================================
    -- SCHRITT 8: Log-Tabelle synchronisieren, Views + Trigger neu
    -- erstellen via SECURITY DEFINER Hilfsfunktion (hat versions-Rechte).
    -- ================================================================
    PERFORM versions._pgvsalter_sync(
        mySchema, myTable,
        ddlAction, colName, colNewName, colType
    );

    -- Owner der neu erstellten Views auf den aufrufenden User setzen.
    -- Muss hier (INVOKER) passieren — versions darf keinen OWNER TO hdus setzen.
    EXECUTE format('ALTER VIEW %s OWNER TO %I',      versionView, current_user);
    EXECUTE format('ALTER VIEW %s_time OWNER TO %I', versionView, current_user);

    RAISE NOTICE 'pgvsalter abgeschlossen: %.% erfolgreich synchronisiert.',
        mySchema, myTable;

    RETURN TRUE;
END;
$$;

ALTER FUNCTION versions.pgvsalter(character varying, character varying)
    OWNER TO versions;
ALTER FUNCTION versions.pgvsalter(character varying, character varying)
    SET search_path = pg_catalog, public, versions;
GRANT EXECUTE ON FUNCTION versions.pgvsalter(character varying, character varying)
    TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsalter(character varying, character varying)
    TO versions;

COMMENT ON FUNCTION versions.pgvsalter(character varying, character varying) IS
'Führt eine Schemaänderung sicher durch: entfernt View+Trigger, führt DDL aus,
synchronisiert Log-Tabelle, erstellt View+Trigger neu.

Aufruf:
  SELECT versions.pgvsalter(''public.grenze_so'', ''DROP COLUMN archive'');
  SELECT versions.pgvsalter(''public.grenze_so'', ''ADD COLUMN bemerkung text'');
  SELECT versions.pgvsalter(''public.grenze_so'', ''RENAME COLUMN alt TO neu'');
  SELECT versions.pgvsalter(''public.grenze_so'', ''ALTER COLUMN fl TYPE numeric(12,4)'');

Voraussetzung: Keine uncommitted Änderungen.
Der aufrufende User muss Owner der Originaltabelle und der Version-Views sein.';

-- ============================================================
-- search_path für alle SECURITY DEFINER Funktionen sichern
--
--  Bei SECURITY DEFINER läuft die Funktion als versions-Role.
--  Ohne expliziten search_path könnte ein Angreifer Objekte
--  in einem Schema vor pg_catalog platzieren und so Systemfunktionen
--  überschreiben. SET search_path = ... verhindert das.
-- ============================================================
ALTER FUNCTION versions._pgvsalter_sync(text,text,text,text,text,text)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions._hasserial(character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions._primarykey(character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvs_version_record()
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvscheck(character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvscommit(character varying, text)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvscheckout(anyelement, bigint)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvscheckout(anyelement, bigint, text)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsdrop(character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsincrementalupdate(character varying, character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsinit(character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvslogview(character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsmerge(character varying, integer, character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsrevert(character varying)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsrevision()
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsrollback(character varying, integer)
    SET search_path = pg_catalog, public, versions;
ALTER FUNCTION versions.pgvsupdatecheck(character varying)
    SET search_path = pg_catalog, public, versions;

-- ============================================================
-- Permissions
-- ============================================================
GRANT CREATE, USAGE ON SCHEMA public   TO postgres;
GRANT CREATE, USAGE ON SCHEMA public   TO PUBLIC;
GRANT CREATE, USAGE ON SCHEMA versions TO versions;
GRANT CREATE, USAGE ON SCHEMA versions TO postgres;
GRANT CREATE, USAGE ON SCHEMA versions TO PUBLIC;

GRANT USAGE ON TYPE versions.checkout  TO PUBLIC;
GRANT USAGE ON TYPE versions.checkout  TO versions;
GRANT USAGE ON TYPE versions.conflicts TO PUBLIC;
GRANT USAGE ON TYPE versions.conflicts TO versions;
GRANT USAGE ON TYPE versions.logview   TO PUBLIC;
GRANT USAGE ON TYPE versions.logview   TO versions;

GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
    ON TABLE versions.version_tables         TO versions;
GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
    ON TABLE versions.version_tables_logmsg  TO versions;
GRANT SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
    ON TABLE versions.version_tags           TO versions;

GRANT EXECUTE ON FUNCTION versions._pgvsalter_sync(text,text,text,text,text,text)      TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions._pgvsalter_sync(text,text,text,text,text,text)      TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsalter(character varying,character varying)       TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsalter(character varying,character varying)       TO versions;
GRANT EXECUTE ON FUNCTION versions._hasserial(character varying)                        TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions._hasserial(character varying)                        TO versions;
GRANT EXECUTE ON FUNCTION versions._primarykey(character varying)                       TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions._primarykey(character varying)                       TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvs_version_record()                                TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvs_version_record()                                TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvscheck(character varying)                         TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvscheck(character varying)                         TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvscommit(character varying, text)                  TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvscommit(character varying, text)                  TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvscheckout(anyelement, bigint)                     TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvscheckout(anyelement, bigint)                     TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvscheckout(anyelement, bigint, text)               TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvscheckout(anyelement, bigint, text)               TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsdrop(character varying)                          TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsdrop(character varying)                          TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsincrementalupdate(character varying,character varying) TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsincrementalupdate(character varying,character varying) TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsinit(character varying)                          TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsinit(character varying)                          TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvslogview(character varying)                       TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvslogview(character varying)                       TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsmerge(character varying, integer, character varying) TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsmerge(character varying, integer, character varying) TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsrevert(character varying)                        TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsrevert(character varying)                        TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsrevision()                                       TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsrevision()                                       TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsrollback(character varying, integer)             TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsrollback(character varying, integer)             TO versions;
GRANT EXECUTE ON FUNCTION versions.pgvsupdatecheck(character varying)                   TO PUBLIC;
GRANT EXECUTE ON FUNCTION versions.pgvsupdatecheck(character varying)                   TO versions;

GRANT versions TO current_user;
ALTER DEFAULT PRIVILEGES IN SCHEMA public, versions GRANT ALL ON TABLES TO versions;
ALTER DEFAULT PRIVILEGES IN SCHEMA versions, public GRANT EXECUTE ON FUNCTIONS TO versions;
ALTER DEFAULT PRIVILEGES IN SCHEMA versions, public GRANT USAGE, SELECT ON SEQUENCES TO versions;
GRANT ALL ON ALL TABLES IN SCHEMA public, versions TO versions;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA versions, public TO versions;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA versions, public TO versions;
