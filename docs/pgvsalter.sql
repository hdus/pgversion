-- ================================================================
-- Hilfsfunktion: führt DDL auf der Originaltabelle aus.
-- SECURITY INVOKER — läuft im Kontext des aufrufenden Users,
-- der Owner der Tabelle sein muss.
-- ================================================================
CREATE OR REPLACE FUNCTION versions._pgvsalter_ddl(
    _schema  text,
    _table   text,
    _ddl     text)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
    SECURITY INVOKER
    PARALLEL UNSAFE
    COST 100
AS $$
BEGIN
    EXECUTE format('ALTER TABLE %I.%I %s', _schema, _table, _ddl);
END;
$$;

ALTER FUNCTION versions._pgvsalter_ddl(text, text, text)
    OWNER TO versions;
ALTER FUNCTION versions._pgvsalter_ddl(text, text, text)
    SET search_path = pg_catalog, public, versions;
GRANT EXECUTE ON FUNCTION versions._pgvsalter_ddl(text, text, text)
    TO PUBLIC;

-- ================================================================
-- Hilfsfunktion: droppt Trigger und Views auf dem Version-View.
-- SECURITY INVOKER — läuft im Kontext des aufrufenden Users,
-- der Owner der Views sein muss.
-- ================================================================
CREATE OR REPLACE FUNCTION versions._pgvsalter_dropviews(
    _versionview text)
    RETURNS void
    LANGUAGE plpgsql
    VOLATILE
    SECURITY INVOKER
    PARALLEL UNSAFE
    COST 100
AS $$
BEGIN
    EXECUTE format(
        'DROP TRIGGER IF EXISTS pgvs_version_record_trigger ON %s',
        _versionview
    );
    EXECUTE format('DROP VIEW IF EXISTS %s',      _versionview);
    EXECUTE format('DROP VIEW IF EXISTS %s_time', _versionview);
END;
$$;

ALTER FUNCTION versions._pgvsalter_dropviews(text)
    OWNER TO versions;
ALTER FUNCTION versions._pgvsalter_dropviews(text)
    SET search_path = pg_catalog, public, versions;
GRANT EXECUTE ON FUNCTION versions._pgvsalter_dropviews(text)
    TO PUBLIC;


-- ================================================================
-- Hauptfunktion
-- ================================================================
CREATE OR REPLACE FUNCTION versions.pgvsalter(
    _param1 character varying,
    _param2 character varying)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY DEFINER
    PARALLEL UNSAFE
    COST 100
AS $$
-- ================================================================
-- versions.pgvsalter(_table, _ddl_statement)
--
--  Führt eine Schemaänderung sicher durch:
--    1. Trigger + Views temporär entfernen (via INVOKER-Hilfsfunktion)
--    2. DDL auf Originaltabelle ausführen (via INVOKER-Hilfsfunktion)
--    3. Log-Tabelle synchronisieren (als versions — DEFINER)
--    4. Views + Trigger neu erstellen (als versions — DEFINER)
--
--  Unterstützte DDL-Formen:
--    ADD COLUMN <n> <typ> [DEFAULT <wert>] [...]
--    DROP COLUMN <n> [CASCADE]
--    ALTER COLUMN <n> TYPE <typ> [USING <expr>]
--    RENAME COLUMN <alt> TO <neu>
--
--  Beispiele:
--    SELECT versions.pgvsalter('public.grenze_so', 'DROP COLUMN archive');
--    SELECT versions.pgvsalter('public.grenze_so', 'ADD COLUMN bemerkung text');
--    SELECT versions.pgvsalter('public.grenze_so', 'ALTER COLUMN flaeche TYPE numeric(12,4)');
--    SELECT versions.pgvsalter('public.grenze_so', 'RENAME COLUMN alt_name TO neu_name');
-- ================================================================
DECLARE
    inTable         ALIAS FOR $1;
    ddlStatement    ALIAS FOR $2;

    pos             INTEGER;
    mySchema        TEXT;
    myTable         TEXT;
    versionView     TEXT;
    versionLogTable TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    hasUncommitted  BOOLEAN;

    attributes      record;
    fields          TEXT := '';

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
    -- SCHRITT 5: Trigger und Views entfernen
    --
    --  Läuft via SECURITY INVOKER Hilfsfunktion im Kontext des
    --  aufrufenden Users — der ist Owner der Views.
    -- ================================================================
    PERFORM versions._pgvsalter_dropviews(versionView);

    RAISE NOTICE 'Trigger und Views temporär entfernt.';

    -- ================================================================
    -- SCHRITT 6: DDL auf Originaltabelle ausführen
    --
    --  Läuft via SECURITY INVOKER Hilfsfunktion im Kontext des
    --  aufrufenden Users — der ist Owner der Originaltabelle.
    -- ================================================================
    PERFORM versions._pgvsalter_ddl(mySchema, myTable, ddlStatement);

    RAISE NOTICE 'DDL auf Originaltabelle ausgeführt.';

    -- ================================================================
    -- SCHRITT 7: Log-Tabelle synchronisieren (als versions — DEFINER)
    -- ================================================================
    IF ddlAction = 'ADD' THEN
        EXECUTE format(
            'ALTER TABLE %s ADD COLUMN IF NOT EXISTS %I %s',
            versionLogTable,
            colName,
            (SELECT udt_name
             FROM information_schema.columns
             WHERE table_schema = mySchema::name
               AND table_name   = myTable::name
               AND column_name  = colName::name)
        );
        RAISE NOTICE
            'Spalte % zur Log-Tabelle hinzugefügt (historische Einträge = NULL).',
            colName;

    ELSIF ddlAction = 'DROP' THEN
        SELECT * INTO myPkeyRec FROM versions._primarykey(inTable);
        IF lower(myPkeyRec.pkey_column) = lower(colName) THEN
            RAISE EXCEPTION
                'Cannot drop primary key column % — this would break versioning.',
                colName;
        END IF;
        EXECUTE format(
            'ALTER TABLE %s DROP COLUMN IF EXISTS %I CASCADE',
            versionLogTable, colName
        );
        RAISE NOTICE 'Spalte % aus Log-Tabelle entfernt.', colName;

    ELSIF ddlAction = 'ALTER_TYPE' THEN
        EXECUTE format(
            'ALTER TABLE %s ALTER COLUMN %I TYPE %s USING %I::%s',
            versionLogTable, colName, colType, colName, colType
        );
        RAISE NOTICE 'Typ von % in Log-Tabelle geändert auf %.', colName, colType;

    ELSIF ddlAction = 'RENAME' THEN
        EXECUTE format(
            'ALTER TABLE %s RENAME COLUMN %I TO %I',
            versionLogTable, colName, colNewName
        );
        RAISE NOTICE 'Spalte % in Log-Tabelle umbenannt zu %.', colName, colNewName;
    END IF;

    -- ================================================================
    -- SCHRITT 8: Primärschlüssel und Feldliste neu aufbauen
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey(inTable);
    myPkeyRaw := myPkeyRec.pkey_column;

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
        fields := fields || ',' || quote_ident(attributes.column_name);
    END LOOP;
    fields := substring(fields, 2);

    -- ================================================================
    -- SCHRITT 9: Version-View neu erstellen
    -- ================================================================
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
        mySchema, myTable,
        myPkeyRaw,
        myPkeyRaw,
        versionLogTable,
        myPkeyRaw, versionLogTable, myPkeyRaw,
        myPkeyRaw, fields,
        versionLogTable,
        myPkeyRaw, versionLogTable, myPkeyRaw
    );

    -- Owner auf den aufrufenden User setzen (identisch zu pgvsinit)
    EXECUTE format('ALTER VIEW %s OWNER TO %I', versionView, session_user);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO versions', versionView);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %s TO PUBLIC',   versionView);

    -- ================================================================
    -- SCHRITT 10: _time View neu erstellen
    -- ================================================================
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

    -- ================================================================
    -- SCHRITT 11: Trigger neu anlegen
    -- ================================================================
    EXECUTE format(
        $sql$
        CREATE TRIGGER pgvs_version_record_trigger
            INSTEAD OF INSERT OR UPDATE OR DELETE ON %s
            FOR EACH ROW EXECUTE PROCEDURE versions.pgvs_version_record()
        $sql$,
        versionView
    );

    -- ================================================================
    -- SCHRITT 12: Schemaänderung protokollieren
    -- ================================================================
    INSERT INTO versions.version_tables_logmsg (version_table_id, revision, logmsg)
    SELECT version_table_id,
           nextval(format('versions.%I',
               mySchema || '_' || myTable || '_revision_seq')),
           format('Schema change: %s', ddlStatement)
    FROM versions.version_tables
    WHERE version_table_schema = mySchema::name
      AND version_table_name   = myTable::name;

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

Voraussetzung: Keine uncommitted Änderungen.';
