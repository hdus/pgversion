CREATE OR REPLACE FUNCTION versions.pgvs_version_record()
    RETURNS trigger
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY INVOKER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    inTable         TEXT;
    pkey_result     RECORD;
    pkey            TEXT;
    pgvslog         TEXT;
    attributes      RECORD;
    fields          TEXT := '';
    field_values    TEXT := '';
    qry             TEXT;
BEGIN
    -- ================================================================
    -- SCHRITT 1: Originaltabelle aus View-Name ableiten
    --
    --  Der Trigger feuert auf dem View <schema>.<table>_version.
    --  Die Originaltabelle ist <schema>.<table> — also alles vor
    --  dem letzten '_version'-Suffix im qualifizierten Namen.
    --
    --  FIX: Original verwendete:
    --    substring(TG_TABLE_SCHEMA||'.'||TG_TABLE_NAME
    --              from 0
    --              for position('_version' in ...))
    --  Das ist korrekt solange '_version' nur einmal vorkommt.
    --  Explizitere Variante: '_version' am Ende des Tabellennamens
    --  abschneiden via regexp_replace.
    -- ================================================================
    inTable := TG_TABLE_SCHEMA || '.' ||
               regexp_replace(TG_TABLE_NAME, '_version$', '');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel und Log-Tabellenname ermitteln
    -- ================================================================
    SELECT * INTO pkey_result FROM versions._primarykey(inTable);
    pkey    := quote_ident(pkey_result.pkey_column);
    pgvslog := format('versions.%I', TG_TABLE_SCHEMA || '_' || TG_TABLE_NAME || '_log');

    -- ================================================================
    -- SCHRITT 3: Feldlisten aufbauen
    --
    --  Bei INSERT: PKey wird ausgeschlossen — er kommt aus der
    --              Sequence der Log-Tabelle (neuer Datensatz).
    --  Bei UPDATE/DELETE: PKey wird eingeschlossen — der bestehende
    --              PKey-Wert muss erhalten bleiben.
    --
    --  FIX: column_default NOT LIKE 'nextval%' OR column_default IS NULL
    --       — NULL NOT LIKE gibt NULL (nicht TRUE), daher war der
    --       OR-Zweig nötig. Sauberer: coalesce(column_default,'') NOT LIKE.
    --
    --  FIX: identity_generation IS NULL fehlt im Original — IDENTITY-
    --       Spalten haben column_default = NULL, würden also durch den
    --       coalesce-Check durchfallen und fälschlicherweise aufgenommen.
    --
    --  FIX: Die doppelte qry-Konstruktion (IF INSERT / ELSE) wird durch
    --       eine einzige Abfrage mit einem konditionalen AND ersetzt.
    -- ================================================================
    FOR attributes IN
        SELECT column_name
        FROM information_schema.columns
        WHERE table_schema        = TG_TABLE_SCHEMA::name
          AND table_name          = TG_TABLE_NAME::name
          AND column_name         NOT IN ('action','project','systime',
                                          'revision','logmsg','commit')
          AND coalesce(column_default, '') NOT LIKE 'nextval%'
          AND identity_generation IS NULL
          -- Bei INSERT den PKey ausschliessen (wird durch Sequence gesetzt)
          AND (TG_OP <> 'INSERT' OR column_name <> pkey_result.pkey_column)
        ORDER BY ordinal_position
    LOOP
        fields       := fields       || ', ' || quote_ident(attributes.column_name);
        field_values := field_values || ',$1.' || quote_ident(attributes.column_name);
    END LOOP;

    fields       := substring(fields,       2);
    field_values := substring(field_values, 2);

    -- ================================================================
    -- SCHRITT 4: Log-Eintrag schreiben
    --
    --  FIX: date_part('epoch', now()::TIMESTAMPTZ) * 1000::double precision
    --       → sauberer Cast auf BIGINT, konsistent mit allen anderen
    --       Funktionen.
    --
    --  FIX: INSERT + UPDATE haben identische Logik (beide verwenden NEW)
    --       — in einem Zweig zusammengefasst.
    -- ================================================================
    qry := format(
        $sql$
        INSERT INTO %s (%s, action, project, systime, revision, logmsg, commit)
        SELECT %s, %L, current_user,
               (extract(epoch FROM now()::TIMESTAMPTZ) * 1000)::bigint,
               NULL, NULL, FALSE
        $sql$,
        pgvslog,
        fields,
        field_values,
        lower(TG_OP)
    );

    IF TG_OP IN ('INSERT', 'UPDATE') THEN
        EXECUTE qry USING NEW;
        RETURN NEW;
    ELSIF TG_OP = 'DELETE' THEN
        EXECUTE qry USING OLD;
        RETURN OLD;
    END IF;

    -- Sollte nie erreicht werden, aber PL/pgSQL erfordert RETURN
    RETURN NULL;
END;
$$;
