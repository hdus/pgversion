CREATE OR REPLACE FUNCTION versions._primarykey(
    IN  intable     character varying,
    OUT pkey_column character varying,
    OUT success     boolean)
    RETURNS record
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY INVOKER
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
