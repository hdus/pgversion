CREATE OR REPLACE FUNCTION versions.pgvsupdatecheck(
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
    inRevision  ALIAS FOR $1;
    inMajor     INTEGER;
    inMinor     INTEGER;
    aktMajor    INTEGER;
    aktMinor    INTEGER;
    aktRevision TEXT;
BEGIN
    -- ================================================================
    -- Versions-Strings parsen und vergleichen
    --
    --  Format erwartet: 'X.Y' (z.B. '1.7')
    --
    --  FIX: to_number(substr(...), '9') ist fehleranfällig — wenn der
    --       String kein gültiges Format hat gibt to_number einen Fehler.
    --       Ersetzt durch split_part() + CAST, robuster und lesbarer.
    --
    --  FIX: versions.pgvsrevision() wurde zweimal aufgerufen — einmal
    --       für Major, einmal für Minor. Jetzt einmal in aktRevision
    --       gespeichert.
    --
    --  FIX: EXECUTE 'select versions._update07()' für einen Funktions-
    --       aufruf ohne dynamische Identifier ist unnötig — direkter
    --       Aufruf via PERFORM.
    --
    --  FIX: RETURN revision am Ende war toter Code — revision ist nicht
    --       deklariert und wird nach dem IF/ELSE nie erreicht. Entfernt.
    -- ================================================================
    aktRevision := versions.pgvsrevision();

    inMajor  := split_part(inRevision,  '.', 1)::INTEGER;
    inMinor  := split_part(inRevision,  '.', 2)::INTEGER;
    aktMajor := split_part(aktRevision, '.', 1)::INTEGER;
    aktMinor := split_part(aktRevision, '.', 2)::INTEGER;

    IF aktMinor >= 7 AND inMinor < 7 THEN
        PERFORM versions._update07();
        RETURN FALSE;
    ELSE
        RETURN TRUE;
    END IF;
END;
$$;
