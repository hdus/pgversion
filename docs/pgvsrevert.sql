CREATE OR REPLACE FUNCTION versions.pgvsrevert(
    _param1 character varying)
    RETURNS integer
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
