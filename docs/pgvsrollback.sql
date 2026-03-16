CREATE OR REPLACE FUNCTION versions.pgvsrollback(
    _param1 character varying,
    _param2 integer)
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
