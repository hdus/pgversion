CREATE OR REPLACE FUNCTION versions.pgvscheckout(
    _in_table anyelement,
    revision  bigint)
    RETURNS SETOF anyelement
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY INVOKER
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
