CREATE OR REPLACE FUNCTION versions.pgvsincrementalupdate(
    in_new_layer character varying,
    in_old_layer character varying)
    RETURNS text
    LANGUAGE plpgsql
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $$
DECLARE
    old_layer       TEXT;
    new_layer       TEXT;
    old_schema      TEXT;
    new_schema      TEXT;
    old_pkey_rec    RECORD;
    new_pkey_rec    RECORD;
    old_geo_rec     RECORD;
    new_geo_rec     RECORD;
    attributes      RECORD;
    att_check       RECORD;

    old_fields      TEXT := '';
    where_fields    TEXT := '';
    missing_columns TEXT := '';
    insub_query     TEXT;
    qry_delete      TEXT;
    qry_insert      TEXT;
    row_count       INTEGER := 0;
    pos             INTEGER;
    result          TEXT[];
BEGIN
    -- ================================================================
    -- SCHRITT 1: Schema/Tabelle für old_layer und new_layer extrahieren
    -- ================================================================
    pos := strpos(in_old_layer, '.');
    IF pos = 0 THEN
        old_schema := 'public';
        old_layer  := in_old_layer;
    ELSE
        old_schema := substr(in_old_layer, 1, pos - 1);
        old_layer  := substr(in_old_layer, pos + 1);
    END IF;

    pos := strpos(in_new_layer, '.');
    IF pos = 0 THEN
        new_schema := 'public';
        new_layer  := in_new_layer;
    ELSE
        new_schema := substr(in_new_layer, 1, pos - 1);
        new_layer  := substr(in_new_layer, pos + 1);
    END IF;

    -- ================================================================
    -- SCHRITT 2: Geometriespalten ermitteln
    --
    --  FIX: RAISE EXCEPTION + RETURN result nach dem RAISE ist toter
    --       Code — RAISE EXCEPTION bricht ab. result-Appends entfernt.
    -- ================================================================
    SELECT f_geometry_column, type AS geom_type
    INTO old_geo_rec
    FROM public.geometry_columns
    WHERE f_table_schema = old_schema
      AND f_table_name   = old_layer;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Tabelle % ist nicht als Geo-Layer in geometry_columns registriert',
            in_old_layer;
    END IF;

    SELECT f_geometry_column, type AS geom_type
    INTO new_geo_rec
    FROM public.geometry_columns
    WHERE f_table_schema = new_schema
      AND f_table_name   = new_layer;

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Tabelle % ist nicht als Geo-Layer in geometry_columns registriert',
            in_new_layer;
    END IF;

    -- ================================================================
    -- SCHRITT 3: Strukturprüfung — new_layer muss alle Spalten von
    --            old_layer enthalten (ausser Sequenzspalten)
    --
    --  FIX: position('nextval' in lower(column_default)) IS NULL ist
    --       immer FALSE — position() gibt nie NULL zurück ausser wenn
    --       das Argument NULL ist. Korrekter Check:
    --       coalesce(column_default,'') NOT LIKE 'nextval%'
    --       AND identity_generation IS NULL
    --
    --  FIX: Die Query wurde zweimal ausgeführt (einmal für IF FOUND,
    --       einmal für den Loop). Ersetzt durch einmalige Ausführung
    --       mit direktem Loop + Flag.
    -- ================================================================
    FOR att_check IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema        = old_schema::name
          AND table_name          = old_layer::name
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
        EXCEPT
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema = new_schema::name
          AND table_name   = new_layer::name
    LOOP
        missing_columns := missing_columns || E'\n' || att_check.column_name;
    END LOOP;

    IF missing_columns <> '' THEN
        RAISE EXCEPTION
            'Tabelle % entspricht nicht der Struktur von % — fehlende Spalten:%',
            in_new_layer, in_old_layer, missing_columns;
    END IF;

    -- ================================================================
    -- SCHRITT 4: Primärschlüssel ermitteln
    --
    --  FIX: Impliziter Kartesischer JOIN → INNER JOIN (wie in
    --       _primarykey). Hier direkt inline da _primarykey nur einen
    --       PKey zurückgibt und wir schema-spezifisch suchen müssen.
    --  FIX: Toter Code nach RAISE EXCEPTION entfernt.
    -- ================================================================
    SELECT kcu.column_name
    INTO old_pkey_rec
    FROM information_schema.table_constraints  AS tc
    INNER JOIN information_schema.key_column_usage AS kcu
            ON tc.constraint_name = kcu.constraint_name
           AND tc.table_schema    = kcu.table_schema
           AND tc.table_name      = kcu.table_name
    WHERE tc.table_schema    = old_schema::name
      AND tc.table_name      = old_layer::name
      AND tc.constraint_type = 'PRIMARY KEY';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Tabelle % hat keinen Primärschlüssel', in_old_layer;
    END IF;

    SELECT kcu.column_name
    INTO new_pkey_rec
    FROM information_schema.table_constraints  AS tc
    INNER JOIN information_schema.key_column_usage AS kcu
            ON tc.constraint_name = kcu.constraint_name
           AND tc.table_schema    = kcu.table_schema
           AND tc.table_name      = kcu.table_name
    WHERE tc.table_schema    = new_schema::name
      AND tc.table_name      = new_layer::name
      AND tc.constraint_type = 'PRIMARY KEY';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Tabelle % hat keinen Primärschlüssel', in_new_layer;
    END IF;

    -- ================================================================
    -- SCHRITT 5: Feldlisten und WHERE-Bedingungen aufbauen
    --
    --  old_fields:    alle Nicht-Geometrie-, Nicht-Sequenz-Spalten
    --  where_fields:  Vergleichsbedingungen für Änderungserkennung
    --                 (bool-Spalten direkt vergleichen, andere via
    --                 coalesce(x::text,'') für NULL-Sicherheit)
    --
    --  FIX: identity_generation IS NULL ergänzt für IDENTITY-Spalten.
    -- ================================================================
    FOR attributes IN
        SELECT column_name AS att, data_type AS typ
        FROM information_schema.columns
        WHERE table_schema        = old_schema::name
          AND table_name          = old_layer::name
          AND column_name        <> old_geo_rec.f_geometry_column::name
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
        ORDER BY ordinal_position
    LOOP
        old_fields := old_fields || ',' || quote_ident(attributes.att);

        IF old_pkey_rec.column_name <> attributes.att THEN
            IF attributes.typ = 'boolean' THEN
                where_fields := where_fields
                    || ' AND n.' || quote_ident(attributes.att)
                    || ' = o.'  || quote_ident(attributes.att);
            ELSE
                where_fields := where_fields
                    || ' AND coalesce(n.' || quote_ident(attributes.att) || '::text, '''')'
                    || ' = coalesce(o.'  || quote_ident(attributes.att) || '::text, '''')';
            END IF;
        END IF;
    END LOOP;

    -- ================================================================
    -- SCHRITT 6: Veraltete Datensätze im Version-View löschen
    --
    --  Löscht alle Datensätze aus dem Version-View deren Geometrie
    --  oder Attribute sich gegenüber dem new_layer geändert haben
    --  oder die im new_layer nicht mehr existieren.
    --
    --  FIX: format() Positionsparameter %1$s..%n$s durch benannte
    --       %I/%s ersetzt — konsistenter und weniger fehleranfällig
    --       bei Änderungen der Parameterliste.
    -- ================================================================
    qry_delete := format(
        $sql$
        DELETE FROM %I.%I
        WHERE %I IN (
            SELECT %I
            FROM %I.%I
            EXCEPT
            SELECT o.%I
            FROM %I.%I AS n
            INNER JOIN %I.%I AS o
                    ON md5(n.%I::TEXT) = md5(o.%I::TEXT)
                   AND o.%I && n.%I
            WHERE TRUE %s
        )
        $sql$,
        old_schema, old_layer || '_version',
        old_pkey_rec.column_name,
        old_pkey_rec.column_name,
        old_schema, old_layer,
        old_pkey_rec.column_name,
        new_schema, new_layer,
        old_schema, old_layer,
        new_geo_rec.f_geometry_column, old_geo_rec.f_geometry_column,
        old_geo_rec.f_geometry_column, new_geo_rec.f_geometry_column,
        where_fields
    );

    EXECUTE qry_delete;
    GET DIAGNOSTICS row_count = ROW_COUNT;
    result := array_append(result, format('%s Objekte archiviert', row_count));

    -- ================================================================
    -- SCHRITT 7: Neue und geänderte Datensätze in Version-View einfügen
    --
    --  Fügt alle Datensätze aus new_layer ein die im Version-View
    --  noch nicht (oder nicht mehr in der aktuellen Form) vorhanden sind.
    -- ================================================================
    insub_query := format(
        $sql$
        SELECT %I AS %I %s
        FROM %I.%I AS n
        WHERE %I IN (
            SELECT %I FROM %I.%I
            EXCEPT
            SELECT n.%I
            FROM %I.%I AS n
            INNER JOIN %I.%I AS o
                    ON md5(n.%I::TEXT) = md5(o.%I::TEXT)
                   AND o.%I && n.%I
            WHERE TRUE %s
        )
        $sql$,
        new_geo_rec.f_geometry_column, old_geo_rec.f_geometry_column,
        old_fields,
        new_schema, new_layer,
        new_pkey_rec.column_name,
        new_pkey_rec.column_name, new_schema, new_layer,
        new_pkey_rec.column_name,
        new_schema, new_layer,
        old_schema, old_layer || '_version',
        new_geo_rec.f_geometry_column, old_geo_rec.f_geometry_column,
        old_geo_rec.f_geometry_column, new_geo_rec.f_geometry_column,
        where_fields
    );

    qry_insert := format(
        'INSERT INTO %I.%I (%I%s) %s',
        old_schema,
        old_layer || '_version',
        old_geo_rec.f_geometry_column,
        old_fields,
        insub_query
    );

    EXECUTE qry_insert;
    GET DIAGNOSTICS row_count = ROW_COUNT;
    result := array_append(result, format('%s Objekte neu eingefügt', row_count));

    result := array_append(result, 'true');
    RETURN result::TEXT;
END;
$$;
