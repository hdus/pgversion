CREATE OR REPLACE FUNCTION versions.pgvscommit(
    _param1 character varying,
    _param2 text)
    RETURNS SETOF versions.conflicts
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY INVOKER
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
