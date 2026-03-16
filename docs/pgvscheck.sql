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
