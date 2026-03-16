-- ============================================================
-- pgvs Diagnose-Queries
-- Alle als der User ausführen der den View abfragt
-- ============================================================

-- 1. Aktueller User und seine Rollen
SELECT current_user, session_user,
       array_agg(rolname) AS mitglied_in
FROM pg_roles r
WHERE pg_has_role(current_user, r.oid, 'member')
GROUP BY current_user, session_user;

-- 2. Wie viele Zeilen in der Log-Tabelle, aufgeteilt nach commit/project
SELECT commit, project, action, count(*)
FROM versions.public_grenze_so_version_log
GROUP BY commit, project, action
ORDER BY commit, project, action;

-- 3. View-Definition anzeigen
SELECT pg_get_viewdef('public.grenze_so_version', true);

-- 4. Was UNION 1 des Views zurückgibt (direkte Abfrage der Originaltabelle)
SELECT count(*) AS zeilen_in_originaltabelle
FROM public.grenze_so;

-- 5. Was die NOT IN Subquery des Views liefert
--    (uncommitted Einträge des current_user)
SELECT count(*) AS uncommitted_eintraege_current_user
FROM versions.public_grenze_so_version_log
WHERE NOT commit
  AND project::name = current_user;

-- 6. Was UNION 2 des Views zurückgeben würde
SELECT count(*) AS uncommitted_aenderungen_sichtbar
FROM versions.public_grenze_so_version_log v_log
INNER JOIN (
    SELECT id,
           max(version_log_id) AS version_log_id,
           min(action)         AS action
    FROM versions.public_grenze_so_version_log
    WHERE NOT commit
      AND project::name = current_user
    GROUP BY id
) latest ON v_log.version_log_id = latest.version_log_id
WHERE latest.action <> 'delete';

-- 7. Sind die Initialdaten committed?
SELECT commit, count(*), min(revision), max(revision)
FROM versions.public_grenze_so_version_log
GROUP BY commit;

-- 8. Direkte Simulation von UNION 1 des Views
SELECT count(*)
FROM public.grenze_so v
WHERE v.id NOT IN (
    SELECT v_log.id
    FROM versions.public_grenze_so_version_log v_log
    INNER JOIN (
        SELECT id,
               max(version_log_id) AS version_log_id,
               min(action)         AS action
        FROM versions.public_grenze_so_version_log
        WHERE NOT commit
          AND project::name = current_user
        GROUP BY id
    ) latest ON v_log.version_log_id = latest.version_log_id
);
