CREATE OR REPLACE FUNCTION versions.pgvsmerge(
    "inTable"       character varying,
    "targetGid"     integer,
    "targetProject" character varying)
    RETURNS boolean
    LANGUAGE plpgsql
    VOLATILE
    CALLED ON NULL INPUT
    SECURITY INVOKER
    PARALLEL UNSAFE
    COST 100
AS $$
DECLARE
    mySchema        TEXT;
    myTable         TEXT;
    myPkeyRec       record;
    myPkeyRaw       TEXT;
    myPkey          TEXT;
    versionLogTable TEXT;

    sourceProject   TEXT;
    cols            TEXT;
    myTimestamp     BIGINT;
    conflictCheck   record;
    merged          BOOLEAN := FALSE;
    pos             INTEGER;
BEGIN
    sourceProject := current_user;

    -- ================================================================
    -- SCHRITT 1: Schema und Tabellennamen extrahieren
    -- ================================================================
    pos := strpos("inTable", '.');
    IF pos = 0 THEN
        mySchema := 'public';
        myTable  := "inTable";
    ELSE
        mySchema := substr("inTable", 1, pos - 1);
        myTable  := substr("inTable", pos + 1);
    END IF;

    versionLogTable := format('versions.%I', mySchema || '_' || myTable || '_version_log');

    -- ================================================================
    -- SCHRITT 2: Primärschlüssel ermitteln
    -- ================================================================
    SELECT * INTO myPkeyRec FROM versions._primarykey("inTable");
    myPkeyRaw := myPkeyRec.pkey_column;
    myPkey    := quote_ident(myPkeyRaw);

    -- ================================================================
    -- SCHRITT 3: Spaltenliste für späteres INSERT ermitteln
    --
    --  FIX: Original verwendete EXECUTE ... USING für diese Abfrage,
    --       was korrekt war. Beibehalten, aber identity_generation-
    --       Spalten ausschliessen damit der INSERT in die Log-Tabelle
    --       nicht an IDENTITY-Constraints scheitert.
    -- ================================================================
    SELECT array_to_string(
               array_agg(quote_ident(column_name::name) ORDER BY ordinal_position),
               ','
           )
    INTO cols
    FROM information_schema.columns
    WHERE table_schema        = mySchema::name
      AND table_name          = myTable::name
      AND column_default      NOT LIKE 'nextval%'
      AND identity_generation IS NULL;

    -- ================================================================
    -- SCHRITT 4: Timestamp einmalig setzen
    --
    --  FIX: round() ist für BIGINT unnötig — extract()*1000 liefert
    --       bereits einen ganzzahligen Wert wenn als BIGINT gecastet.
    -- ================================================================
    myTimestamp := (extract(epoch FROM now()::TIMESTAMPTZ) * 1000)::BIGINT;

    -- ================================================================
    -- SCHRITT 5: Konfliktprüfung
    --
    --  Prüft ob der Zieldatensatz (targetGid) im targetProject
    --  uncommitted ist UND ob andere User denselben Datensatz
    --  inzwischen committed haben (Konflikt).
    --
    --  FIX: targetProject und targetGid wurden per Stringkonkatenation
    --       eingebettet — SQL-Injection-Risiko. Ersetzt durch %L/%s
    --       in format().
    --
    --  FIX: Original hatte kein b.max in der SELECT-Liste der b-CTE,
    --       aber referenzierte conflictCheck.conflict_version_log_id
    --       im RAISE NOTICE. Das würde einen Fehler geben. Korrigiert.
    -- ================================================================
    FOR conflictCheck IN EXECUTE format(
        $sql$
        SELECT
            a.%I                    AS objectkey,
            a.systime               AS mysystime,
            a.project               AS myuser,
            b.systime               AS conflict_systime,
            b.project               AS conflict_user,
            b.max_version_log_id    AS conflict_version_log_id
        FROM (
            SELECT %I,
                   max(systime)        AS systime,
                   max(version_log_id) AS max_version_log_id,
                   project
            FROM %s
            WHERE project    = %L
              AND NOT commit
              AND %I         = %s
            GROUP BY %I, project
        ) AS a
        INNER JOIN (
            SELECT %I,
                   max(systime)        AS systime,
                   max(version_log_id) AS max_version_log_id,
                   project
            FROM %s
            WHERE commit
              AND project <> %L
            GROUP BY %I, project
        ) AS b ON a.%I = b.%I
              AND a.%I = %s
        WHERE a.systime < b.systime
        $sql$,
        -- SELECT objectkey
        myPkeyRaw,
        -- a CTE
        myPkeyRaw,
        versionLogTable,
        "targetProject",
        myPkeyRaw, "targetGid",
        myPkeyRaw,
        -- b CTE
        myPkeyRaw,
        versionLogTable,
        "targetProject",
        myPkeyRaw,
        -- JOIN + WHERE
        myPkeyRaw, myPkeyRaw,
        myPkeyRaw, "targetGid"
    )
    LOOP
        RAISE NOTICE 'objectkey=% mysystime=% myuser=% conflict_systime=% conflict_user=% conflict_version_log_id=%',
            conflictCheck.objectkey,
            conflictCheck.mysystime,
            conflictCheck.myuser,
            conflictCheck.conflict_systime,
            conflictCheck.conflict_user,
            conflictCheck.conflict_version_log_id;

        -- ============================================================
        -- SCHRITT 6: Merge — Änderungen des targetProject auf den
        --            neuesten Stand bringen
        --
        --  Kopiert den aktuellsten Log-Eintrag des targetGid/targetProject
        --  als neuen Eintrag mit aktuellem Timestamp in die Log-Tabelle.
        --  Dadurch wird die Änderung auf den neuesten Systemzeitpunkt
        --  «rebased» und kann danach konfliktfrei committed werden.
        -- ============================================================
        EXECUTE format(
            $sql$
            INSERT INTO %s (%s, action, project, systime)
            SELECT %s, action, %L AS project, %s AS systime
            FROM %s AS v
            INNER JOIN (
                SELECT max(systime) AS systime
                FROM %s
                WHERE project = %L
                  AND %I      = %s
                GROUP BY %I
            ) AS foo ON v.systime = foo.systime
            WHERE v.%I = %s
            $sql$,
            versionLogTable, cols,
            cols,
            "targetProject",
            myTimestamp,
            versionLogTable,
            versionLogTable,
            "targetProject",
            myPkeyRaw, "targetGid",
            myPkeyRaw,
            myPkeyRaw, "targetGid"
        );

        merged := TRUE;
    END LOOP;

    -- ================================================================
    -- SCHRITT 7: Alte uncommitted Einträge des sourceProject löschen
    --
    --  Nur wenn sourceProject <> targetProject (d.h. ein anderer User
    --  führt den Merge durch). Löscht veraltete Log-Einträge die vor
    --  dem Merge-Timestamp liegen.
    --
    --  FIX: sourceProject und myTimestamp per format(%L/%s) statt
    --       Stringkonkatenation.
    -- ================================================================
    IF sourceProject <> "targetProject" THEN
        EXECUTE format(
            $sql$
            DELETE FROM %s
            WHERE %I         = %s
              AND project     = %L
              AND NOT commit
              AND systime     < %s
            $sql$,
            versionLogTable,
            myPkeyRaw, "targetGid",
            sourceProject,
            myTimestamp
        );
    END IF;

    RETURN TRUE;
END;
$$;
