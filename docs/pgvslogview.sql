CREATE OR REPLACE FUNCTION versions.pgvslogview(
    _param1 character varying)
    RETURNS SETOF versions.logview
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
            logt.revision,
            to_timestamp(logt.systime / 1000.0)::TIMESTAMP WITHOUT TIME ZONE AS log_time,
            logt.logmsg,
            logt.project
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
