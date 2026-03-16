CREATE OR REPLACE FUNCTION versions.pgvsdrop(
    _param1 character varying)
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
