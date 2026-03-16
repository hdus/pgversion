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

    IF maxPkey IS NULL THEN
        RAISE EXCEPTION
            'The table %.% is empty, but must contain at least one record for correct initialization.',
            mySchema, myTable;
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
