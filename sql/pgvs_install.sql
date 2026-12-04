-- =====================================================================
-- pgvs — PostgreSQL Versioning System
-- Install AND upgrade script (idempotent)
--
--   * fresh database          -> installs pgvs 3.0
--   * database with pgvs 2.x  -> migrates metadata and all versioned
--                                tables in place (history is kept)
--   * database with pgvs 3.x  -> refreshes functions, views and triggers
--
-- Run as superuser or as a role that may create roles and is member of
-- the owner role "versions". The whole script runs in one transaction.
--
-- Security model
--   versions      owner of every pgvs object (NOLOGIN). Nobody needs to
--                 be a member for daily work.
--   pgvs_editor   group role for editors: may read/write the *_version
--                 views, read history and call the pgvs functions.
--                 GRANT pgvs_editor TO <user>;
--   pgvs_proxy    roles that edit on behalf of other users (web backends
--                 with one shared DB login). Members may set
--                     SET pgvs.editor = '<real user>';
--                 and pgvs records that name instead of session_user.
--
-- The editor identity is versions.pgvs_user(): session_user, or
-- pgvs.editor for members of pgvs_proxy.
-- =====================================================================

BEGIN;

SET LOCAL client_min_messages = warning;
SET LOCAL check_function_bodies = false;

-- ---------------------------------------------------------------------
-- 1. Roles and schema
-- ---------------------------------------------------------------------
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'versions') THEN
        CREATE ROLE versions NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pgvs_editor') THEN
        CREATE ROLE pgvs_editor NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pgvs_proxy') THEN
        CREATE ROLE pgvs_proxy NOLOGIN;
    END IF;
END
$$;

-- legacy installations made users members of "versions"; they keep
-- working because "versions" can do everything pgvs_editor can.
GRANT pgvs_editor TO versions;

CREATE SCHEMA IF NOT EXISTS versions;
ALTER SCHEMA versions OWNER TO versions;
REVOKE ALL ON SCHEMA versions FROM PUBLIC;
GRANT USAGE ON SCHEMA versions TO pgvs_editor;

-- ---------------------------------------------------------------------
-- 2. Types (kept compatible with pgvs 2.x / the QGIS plugin)
-- ---------------------------------------------------------------------
DO $$
BEGIN
    IF to_regtype('versions.conflicts') IS NULL THEN
        CREATE TYPE versions.conflicts AS (
            objectkey               bigint,
            mysystime               bigint,
            myuser                  text,
            myversion_log_id        bigint,
            conflict_systime        bigint,
            conflict_user           text,
            conflict_version_log_id bigint);
    END IF;
    IF to_regtype('versions.logview') IS NULL THEN
        CREATE TYPE versions.logview AS (
            revision bigint,
            datum    timestamp,
            logmsg   text,
            project  text);
    END IF;
END
$$;
ALTER TYPE versions.conflicts OWNER TO versions;
ALTER TYPE versions.logview   OWNER TO versions;

DROP TYPE IF EXISTS versions.checkout CASCADE;   -- unused since 2.x
DROP TYPE IF EXISTS versions._tableinfo CASCADE;
CREATE TYPE versions._tableinfo AS (
    version_table_id bigint,
    tbl              regclass,   -- original table
    vw               regclass,   -- <table>_version view
    log              regclass,   -- versions.<schema>_<table>_version_log
    pkey             name,
    seq              regclass,   -- sequence feeding the primary key
    geom             name,       -- geometry column or NULL
    head             bigint);    -- current HEAD revision
ALTER TYPE versions._tableinfo OWNER TO versions;

-- ---------------------------------------------------------------------
-- 3. Metadata tables
-- ---------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS versions.version_tables (
    version_table_id             bigserial PRIMARY KEY,
    version_table_schema         varchar,
    version_table_name           varchar,
    version_view_schema          varchar,
    version_view_name            varchar,
    version_view_pkey            varchar,
    version_view_geometry_column varchar);
ALTER TABLE versions.version_tables
    ADD COLUMN IF NOT EXISTS head_revision bigint NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS versions.version_tables_logmsg (
    id               bigserial PRIMARY KEY,
    version_table_id bigint,
    revision         bigint,
    logmsg           varchar,
    systime          bigint,
    project          varchar);

-- 2.x stored revision as varchar
DO $$
BEGIN
    IF (SELECT data_type FROM information_schema.columns
        WHERE table_schema = 'versions' AND table_name = 'version_tables_logmsg'
          AND column_name = 'revision') <> 'bigint' THEN
        ALTER TABLE versions.version_tables_logmsg
            ALTER COLUMN revision TYPE bigint USING nullif(revision, '')::bigint;
    END IF;
END
$$;
ALTER TABLE versions.version_tables_logmsg
    ALTER COLUMN systime SET DEFAULT (extract(epoch FROM now()) * 1000)::bigint,
    ALTER COLUMN project DROP DEFAULT;

CREATE TABLE IF NOT EXISTS versions.version_tags (
    tags_id          bigserial,
    version_table_id bigint NOT NULL,
    revision         bigint NOT NULL,
    tag_text         varchar NOT NULL,
    CONSTRAINT version_tags_pkey PRIMARY KEY (version_table_id, revision, tag_text));

CREATE INDEX IF NOT EXISTS fki_version_tables_fkey
    ON versions.version_tables_logmsg (version_table_id, revision);

ALTER TABLE versions.version_tables_logmsg DROP CONSTRAINT IF EXISTS version_tables_fkey;
ALTER TABLE versions.version_tables_logmsg ADD CONSTRAINT version_tables_fkey
    FOREIGN KEY (version_table_id) REFERENCES versions.version_tables (version_table_id)
    ON DELETE CASCADE ON UPDATE CASCADE;
ALTER TABLE versions.version_tags DROP CONSTRAINT IF EXISTS version_tables_fk;
ALTER TABLE versions.version_tags ADD CONSTRAINT version_tables_fk
    FOREIGN KEY (version_table_id) REFERENCES versions.version_tables (version_table_id)
    ON DELETE CASCADE ON UPDATE CASCADE;

ALTER TABLE versions.version_tables        OWNER TO versions;
ALTER TABLE versions.version_tables_logmsg OWNER TO versions;
ALTER TABLE versions.version_tags          OWNER TO versions;
ALTER SEQUENCE versions.version_tables_version_table_id_seq OWNER TO versions;
ALTER SEQUENCE versions.version_tables_logmsg_id_seq        OWNER TO versions;
ALTER SEQUENCE versions.version_tags_tags_id_seq            OWNER TO versions;

REVOKE ALL ON versions.version_tables, versions.version_tables_logmsg,
              versions.version_tags FROM PUBLIC;
GRANT SELECT ON versions.version_tables, versions.version_tables_logmsg TO pgvs_editor;
GRANT SELECT, INSERT, DELETE ON versions.version_tags TO pgvs_editor;
GRANT USAGE ON SEQUENCE versions.version_tags_tags_id_seq TO pgvs_editor;

-- ---------------------------------------------------------------------
-- 4. Drop all old functions (signatures changed between releases).
--    The trigger function keeps its name and signature, so the
--    triggers on existing views survive.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    f record;
BEGIN
    FOR f IN
        SELECT p.oid::regprocedure AS sig
        FROM pg_proc p
        WHERE p.pronamespace = 'versions'::regnamespace
          AND p.proname <> 'pgvs_version_record'
    LOOP
        EXECUTE format('DROP FUNCTION %s CASCADE', f.sig);
    END LOOP;
END
$$;

-- =====================================================================
-- 5. Internal helpers
-- =====================================================================

-- Revision of the installed pgvs
CREATE FUNCTION versions.pgvsrevision()
    RETURNS text LANGUAGE sql IMMUTABLE
AS $$ SELECT '3.0.0'::text $$;

-- Editor identity
CREATE FUNCTION versions.pgvs_user()
    RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    proxied text := nullif(current_setting('pgvs.editor', true), '');
BEGIN
    IF proxied IS NOT NULL AND pg_has_role(session_user, 'pgvs_proxy', 'MEMBER') THEN
        RETURN proxied;
    END IF;
    RETURN session_user::text;
END;
$$;

-- Current time in ms since epoch (pgvs time unit)
CREATE FUNCTION versions._now_ms()
    RETURNS bigint LANGUAGE sql STABLE
AS $$ SELECT (extract(epoch FROM now()) * 1000)::bigint $$;

-- 'schema.table', 'table' or '"Schema"."Table"' -> regclass
-- Unquoted input is taken literally (pgvs 2.x behaviour, case kept).
CREATE FUNCTION versions._parse_table(intable text)
    RETURNS regclass
    LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    parts  text[];
    pos    int;
    result regclass;
BEGIN
    IF intable IS NULL OR intable = '' THEN
        RAISE EXCEPTION 'pgvs: no table given';
    END IF;
    IF strpos(intable, '"') > 0 THEN
        parts := parse_ident(intable);
        IF array_length(parts, 1) = 1 THEN
            parts := ARRAY['public', parts[1]];
        END IF;
    ELSE
        pos := strpos(intable, '.');
        IF pos = 0 THEN
            parts := ARRAY['public', intable];
        ELSE
            parts := ARRAY[substr(intable, 1, pos - 1), substr(intable, pos + 1)];
        END IF;
    END IF;
    result := to_regclass(format('%I.%I', parts[1], parts[2]));
    IF result IS NULL THEN
        RAISE EXCEPTION 'pgvs: table %.% does not exist', parts[1], parts[2]
            USING ERRCODE = 'undefined_table';
    END IF;
    RETURN result;
END;
$$;

-- Primary key column of a table (single integer column required)
CREATE FUNCTION versions._pkey(tbl regclass)
    RETURNS name
    LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    cols name[];
    typ  regtype;
BEGIN
    SELECT array_agg(a.attname ORDER BY a.attnum), min(a.atttypid::regtype::text)::regtype
      INTO cols, typ
      FROM pg_index i
      JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
     WHERE i.indrelid = tbl AND i.indisprimary;

    IF cols IS NULL THEN
        RAISE EXCEPTION 'pgvs: table % has no primary key', tbl;
    ELSIF array_length(cols, 1) > 1 THEN
        RAISE EXCEPTION 'pgvs: table % has a composite primary key; one integer column is required', tbl;
    ELSIF typ NOT IN ('smallint'::regtype, 'integer'::regtype, 'bigint'::regtype) THEN
        RAISE EXCEPTION 'pgvs: primary key of table % is of type %; an integer column is required', tbl, typ;
    END IF;
    RETURN cols[1];
END;
$$;

-- Sequence feeding a column: serial, identity or DEFAULT nextval(...)
CREATE FUNCTION versions._pkey_sequence(tbl regclass, col name)
    RETURNS regclass
    LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    seq  text;
    dflt text;
BEGIN
    seq := pg_get_serial_sequence(tbl::text, col);
    IF seq IS NOT NULL THEN
        RETURN seq::regclass;
    END IF;
    SELECT pg_get_expr(d.adbin, d.adrelid) INTO dflt
      FROM pg_attrdef d
      JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
     WHERE d.adrelid = tbl AND a.attname = col;
    seq := substring(dflt FROM $re$nextval\('(.+)'::regclass\)$re$);
    IF seq IS NOT NULL THEN
        RETURN seq::regclass;
    END IF;
    RETURN NULL;
END;
$$;

-- Geometry column (first one) or NULL
CREATE FUNCTION versions._geom_column(tbl regclass)
    RETURNS name
    LANGUAGE sql STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
    SELECT a.attname
      FROM pg_attribute a
      JOIN pg_type t ON t.oid = a.atttypid
     WHERE a.attrelid = tbl AND a.attnum > 0 AND NOT a.attisdropped
       AND t.typname IN ('geometry', 'geography')
     ORDER BY a.attnum
     LIMIT 1
$$;

-- Columns of a table in table order.
--   kind 'all'        every user column
--   kind 'insert'     without generated columns
--   kind 'update'     without generated, identity-always and pkey
CREATE FUNCTION versions._columns(tbl regclass, kind text DEFAULT 'all')
    RETURNS name[]
    LANGUAGE sql STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(array_agg(a.attname ORDER BY a.attnum), '{}')
      FROM pg_attribute a
     WHERE a.attrelid = tbl AND a.attnum > 0 AND NOT a.attisdropped
       AND (kind = 'all'
            OR (kind = 'insert' AND a.attgenerated = '')
            OR (kind = 'update' AND a.attgenerated = '' AND a.attidentity <> 'a'
                AND a.attname <> versions._pkey(tbl)))
$$;

-- nextval() for column defaults of the *_version views. Editors have no
-- rights on the sequences; this serves only sequences that feed a column
-- of a versioned table.
CREATE FUNCTION versions.pgvs_nextval(seq regclass)
    RETURNS bigint
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
          FROM versions.version_tables vt
          JOIN pg_namespace n ON n.nspname = vt.version_table_schema
          JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = vt.version_table_name
          JOIN pg_depend d
            ON (d.classid = 'pg_class'::regclass AND d.objid = seq AND d.refobjid = c.oid)
            OR (d.classid = 'pg_attrdef'::regclass AND d.refobjid = seq
                AND d.objid IN (SELECT ad.oid FROM pg_attrdef ad WHERE ad.adrelid = c.oid)))
    THEN
        RAISE EXCEPTION 'pgvs: sequence % does not belong to a versioned table', seq
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN nextval(seq);
END;
$$;

-- Format helper: name[] -> 'p."a", p."b"'
CREATE FUNCTION versions._collist(cols name[], prefix text DEFAULT NULL)
    RETURNS text
    LANGUAGE sql IMMUTABLE
AS $$
    SELECT coalesce(string_agg(
               CASE WHEN prefix IS NULL THEN quote_ident(c)
                    ELSE prefix || '.' || quote_ident(c) END, ', '), '')
      FROM unnest(cols) AS c
$$;

-- Metadata of a versioned table
CREATE FUNCTION versions._info(tbl regclass)
    RETURNS versions._tableinfo
    LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    r  versions._tableinfo;
    vt versions.version_tables%ROWTYPE;
    ns name;
    rn name;
BEGIN
    SELECT n.nspname, c.relname INTO ns, rn
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.oid = tbl;

    SELECT * INTO vt FROM versions.version_tables
     WHERE version_table_schema = ns AND version_table_name = rn;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'pgvs: table %.% is not versioned', ns, rn;
    END IF;

    r.version_table_id := vt.version_table_id;
    r.tbl  := tbl;
    r.vw   := to_regclass(format('%I.%I', vt.version_view_schema, vt.version_view_name));
    r.log  := to_regclass(format('versions.%I', ns || '_' || rn || '_version_log'));
    r.pkey := vt.version_view_pkey;
    r.seq  := versions._pkey_sequence(tbl, r.pkey);
    r.geom := vt.version_view_geometry_column;
    r.head := vt.head_revision;
    IF r.log IS NULL THEN
        RAISE EXCEPTION 'pgvs: log table of %.% is missing', ns, rn;
    END IF;
    RETURN r;
END;
$$;

CREATE FUNCTION versions._info(intable text)
    RETURNS versions._tableinfo
    LANGUAGE sql STABLE
AS $$ SELECT versions._info(versions._parse_table(intable)) $$;

-- Caller (session_user) owns the table, or is a pgvs admin (member of versions)
CREATE FUNCTION versions._assert_owner(tbl regclass)
    RETURNS void
    LANGUAGE plpgsql STABLE
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    owner oid;
BEGIN
    SELECT relowner INTO owner FROM pg_class WHERE oid = tbl;
    IF NOT (pg_has_role(session_user, owner, 'USAGE')
            OR pg_has_role(session_user, 'versions', 'USAGE')) THEN
        RAISE EXCEPTION 'pgvs: only the owner of % may do this', tbl
            USING ERRCODE = 'insufficient_privilege';
    END IF;
END;
$$;

-- ---------------------------------------------------------------------
-- (Re)build view, time view, trigger and grants of a versioned table.
-- Used by pgvsinit and by the upgrade.
-- ---------------------------------------------------------------------
CREATE FUNCTION versions._build_views(tbl regclass)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i    versions._tableinfo := versions._info(tbl);
    cols name[] := versions._columns(tbl, 'all');
    ns   name;
    vn   name;
    d    record;
BEGIN
    SELECT n.nspname, c.relname || '_version' INTO ns, vn
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.oid = tbl;

    EXECUTE format('DROP VIEW IF EXISTS %I.%I', ns, vn || '_time');
    EXECUTE format('DROP VIEW IF EXISTS %I.%I', ns, vn);

    -- Working view: HEAD of the table overlaid with the editor's own
    -- uncommitted changes (latest per object).
    EXECUTE format($v$
        CREATE VIEW %1$I.%2$I AS
        SELECT %3$s
          FROM %4$s o
         WHERE NOT EXISTS (
                SELECT 1 FROM %5$s l
                 WHERE NOT l.commit
                   AND l.project = versions.pgvs_user()
                   AND l.%6$I = o.%6$I)
        UNION ALL
        SELECT %7$s
          FROM (SELECT DISTINCT ON (l.%6$I) l.*
                  FROM %5$s l
                 WHERE NOT l.commit
                   AND l.project = versions.pgvs_user()
                 ORDER BY l.%6$I, l.version_log_id DESC) p
         WHERE p.action <> 'delete'
        $v$,
        ns, vn,
        versions._collist(cols, 'o'),
        tbl, i.log, i.pkey,
        versions._collist(cols, 'p'));

    -- column defaults of the table (serial, identity, DEFAULT ...) also
    -- apply to the view, so QGIS shows them and inserts get them
    FOR d IN
        SELECT a.attname,
               CASE WHEN a.attidentity <> '' OR a.attname = i.pkey
                    THEN format('versions.pgvs_nextval(%L::regclass)',
                                versions._pkey_sequence(tbl, a.attname)::text)
                    ELSE regexp_replace(pg_get_expr(ad.adbin, ad.adrelid),
                                        '(^|[^.\w])nextval\(', '\1versions.pgvs_nextval(', 'g')
               END AS expr
          FROM pg_attribute a
          LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
         WHERE a.attrelid = tbl AND a.attnum > 0 AND NOT a.attisdropped
           AND a.attgenerated = ''
    LOOP
        IF d.expr IS NOT NULL AND d.expr NOT LIKE '%(NULL::regclass)' THEN
            EXECUTE format('ALTER VIEW %I.%I ALTER COLUMN %I SET DEFAULT %s', ns, vn, d.attname, d.expr);
        END IF;
    END LOOP;

    EXECUTE format($t$
        CREATE TRIGGER pgvs_version_record_trigger
            INSTEAD OF INSERT OR UPDATE OR DELETE ON %I.%I
            FOR EACH ROW EXECUTE FUNCTION versions.pgvs_version_record()
        $t$, ns, vn);

    -- Time view: every committed state of every object with its validity
    -- interval [start_time, end_time). Usable by the QGIS temporal
    -- controller and QWC2.
    EXECUTE format($v$
        CREATE VIEW %1$I.%2$I AS
        SELECT row_number() OVER (ORDER BY l.version_log_id) AS rownum,
               to_timestamp(l.systime / 1000.0)::timestamp AS start_time,
               coalesce(to_timestamp(m.systime / 1000.0)::timestamp,
                        '9999-01-01 00:00:00'::timestamp) AS end_time,
               %3$s,
               l.revision, l.rev_to, l.project, l.logmsg, l.action
          FROM %4$s l
          LEFT JOIN versions.version_tables_logmsg m
                 ON m.version_table_id = %5$s AND m.revision = l.rev_to
         WHERE l.commit AND l.action <> 'delete'
        $v$,
        ns, vn || '_time',
        versions._collist(cols, 'l'),
        i.log, i.version_table_id);

    EXECUTE format('ALTER VIEW %I.%I OWNER TO versions', ns, vn);
    EXECUTE format('ALTER VIEW %I.%I OWNER TO versions', ns, vn || '_time');
    EXECUTE format('REVOKE ALL ON %I.%I, %I.%I FROM PUBLIC', ns, vn, ns, vn || '_time');
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %I.%I TO pgvs_editor', ns, vn);
    EXECUTE format('GRANT SELECT ON %I.%I TO pgvs_editor', ns, vn || '_time');
END;
$$;

-- =====================================================================
-- 6. Trigger: writes every edit on <table>_version into the log
-- =====================================================================
CREATE OR REPLACE FUNCTION versions.pgvs_version_record()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i       versions._tableinfo;
    tbl     regclass;
    editor  text := versions.pgvs_user();
    rec     record;
    key     bigint;
    base    bigint;
    dup     boolean;
    cols    name[];
BEGIN
    SELECT to_regclass(format('%I.%I', version_table_schema, version_table_name))
      INTO tbl
      FROM versions.version_tables
     WHERE version_view_schema = TG_TABLE_SCHEMA
       AND version_view_name   = TG_TABLE_NAME;
    IF tbl IS NULL THEN
        RAISE EXCEPTION 'pgvs: view %.% is not registered', TG_TABLE_SCHEMA, TG_TABLE_NAME;
    END IF;
    i := versions._info(tbl);

    IF TG_OP = 'DELETE' THEN
        rec := OLD;
    ELSE
        rec := NEW;
    END IF;
    key := (to_jsonb(rec) ->> i.pkey)::bigint;

    IF TG_OP = 'INSERT' THEN
        IF key IS NULL THEN
            IF i.seq IS NULL THEN
                RAISE EXCEPTION 'pgvs: % needs a value for %', TG_TABLE_NAME, i.pkey;
            END IF;
            key := nextval(i.seq);
            NEW := jsonb_populate_record(NEW, jsonb_build_object(i.pkey, key));
            rec := NEW;
        END IF;
        EXECUTE format('SELECT EXISTS (SELECT 1 FROM %s WHERE %I = $1)', tbl, i.pkey)
           INTO dup USING key;
        IF dup THEN
            RAISE EXCEPTION 'pgvs: duplicate key %=% in %', i.pkey, key, tbl
                USING ERRCODE = 'unique_violation';
        END IF;
    ELSIF TG_OP = 'UPDATE' THEN
        IF (to_jsonb(OLD) ->> i.pkey) IS DISTINCT FROM (to_jsonb(NEW) ->> i.pkey) THEN
            RAISE EXCEPTION 'pgvs: the primary key % of a versioned table cannot be changed', i.pkey;
        END IF;
    END IF;

    -- base revision: kept from the editor's first pending edit of the
    -- object, otherwise the current HEAD
    EXECUTE format($q$
        SELECT base_revision FROM %s
         WHERE NOT commit AND project = $1 AND %I = $2
         ORDER BY version_log_id DESC LIMIT 1 $q$, i.log, i.pkey)
       INTO base USING editor, key;
    base := coalesce(base, i.head);

    cols := versions._columns(tbl, 'all');
    EXECUTE format($q$
        INSERT INTO %s (%s, action, project, systime, revision, logmsg, commit, base_revision)
        SELECT %s, $2, $3, versions._now_ms(), NULL, NULL, false, $4
          FROM (SELECT ($1).*) r $q$,
        i.log, versions._collist(cols), versions._collist(cols, 'r'))
    USING rec, lower(TG_OP), editor, base;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

-- =====================================================================
-- 7. Public API
-- =====================================================================

-- ---------------------------------------------------------------------
-- pgvsinit('schema.table')
--   Runs with the caller's rights: only the table owner can hand the
--   table to the owner role "versions". The rest runs as "versions".
-- ---------------------------------------------------------------------
CREATE FUNCTION versions._pgvsinit(tbl regclass)
    RETURNS boolean
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    ns    name;
    rn    name;
    pkey  name;
    seq   regclass;
    geom  name;
    logname text;
    log   regclass;
    vid   bigint;
    cols  name[];
    cn    name;
BEGIN
    PERFORM versions._assert_owner(tbl);

    SELECT n.nspname, c.relname INTO ns, rn
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.oid = tbl AND c.relkind IN ('r', 'p');
    IF NOT FOUND THEN
        RAISE EXCEPTION 'pgvs: % is not a table', tbl;
    END IF;

    IF EXISTS (SELECT 1 FROM versions.version_tables
                WHERE version_table_schema = ns AND version_table_name = rn) THEN
        RAISE EXCEPTION 'pgvs: table %.% is already versioned', ns, rn;
    END IF;

    IF NOT has_schema_privilege('versions', ns, 'CREATE') THEN
        RAISE EXCEPTION 'pgvs: role "versions" may not create the view in schema %. Run: GRANT CREATE ON SCHEMA % TO versions;',
            quote_ident(ns), quote_ident(ns)
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF NOT has_table_privilege('versions', tbl, 'SELECT, INSERT, UPDATE, DELETE') THEN
        RAISE EXCEPTION 'pgvs: role "versions" has no rights on %. Call pgvsinit as table owner.', tbl
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    pkey := versions._pkey(tbl);
    seq  := versions._pkey_sequence(tbl, pkey);
    IF seq IS NULL THEN
        RAISE EXCEPTION 'pgvs: primary key %.% has no sequence (serial, identity or DEFAULT nextval)', tbl, pkey;
    END IF;
    geom := versions._geom_column(tbl);

    IF EXISTS (SELECT 1 FROM pg_attribute
                WHERE attrelid = tbl AND attnum > 0 AND NOT attisdropped
                  AND attname IN ('version_log_id', 'action', 'project', 'systime', 'revision',
                                  'logmsg', 'commit', 'base_revision', 'rev_to',
                                  'rownum', 'start_time', 'end_time')) THEN
        RAISE EXCEPTION 'pgvs: % uses a column name reserved by pgvs (version_log_id, action, project, systime, revision, logmsg, commit, base_revision, rev_to, rownum, start_time, end_time)', tbl;
    END IF;

    logname := ns || '_' || rn || '_version_log';
    IF octet_length(logname) > 63 OR octet_length(rn || '_version_time') > 63 THEN
        RAISE EXCEPTION 'pgvs: name %.% is too long for versioning (max. 63 bytes for %)', ns, rn, logname;
    END IF;

    -- log table: same columns as the table, no constraints except NOT NULL
    EXECUTE format('CREATE TABLE versions.%I (LIKE %s)', logname, tbl);
    log := format('versions.%I', logname)::regclass;
    EXECUTE format($q$
        ALTER TABLE %s
            ADD COLUMN version_log_id bigserial PRIMARY KEY,
            ADD COLUMN action        varchar NOT NULL,
            ADD COLUMN project       varchar NOT NULL,
            ADD COLUMN systime       bigint  NOT NULL,
            ADD COLUMN revision      bigint,
            ADD COLUMN logmsg        text,
            ADD COLUMN commit        boolean NOT NULL DEFAULT false,
            ADD COLUMN base_revision bigint,
            ADD COLUMN rev_to        bigint $q$, log);
    -- generated columns are plain columns in the log and get no value
    -- for pending inserts
    FOR cn IN SELECT attname FROM pg_attribute
               WHERE attrelid = tbl AND attgenerated <> '' AND NOT attisdropped LOOP
        EXECUTE format('ALTER TABLE %s ALTER COLUMN %I DROP NOT NULL', log, cn);
    END LOOP;

    INSERT INTO versions.version_tables (
        version_table_schema, version_table_name,
        version_view_schema,  version_view_name,
        version_view_pkey,    version_view_geometry_column, head_revision)
    VALUES (ns, rn, ns, rn || '_version', pkey, geom, 0)
    RETURNING version_table_id INTO vid;

    PERFORM versions._create_log_indexes(tbl);

    -- revision 0: the current content
    cols := versions._columns(tbl, 'all');
    EXECUTE format($q$
        INSERT INTO %s (%s, action, project, systime, revision, logmsg, commit)
        SELECT %s, 'insert', versions.pgvs_user(), versions._now_ms(), 0,
               'initial commit revision 0', true
          FROM %s $q$,
        log, versions._collist(cols), versions._collist(cols), tbl);

    INSERT INTO versions.version_tables_logmsg (version_table_id, revision, logmsg, systime, project)
    VALUES (vid, 0, 'initial commit revision 0', versions._now_ms(), versions.pgvs_user());
    INSERT INTO versions.version_tags (version_table_id, revision, tag_text)
    VALUES (vid, 0, 'initial commit revision 0');

    PERFORM versions._build_views(tbl);
    RETURN true;
END;
$$;

CREATE FUNCTION versions._create_log_indexes(tbl regclass)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i  versions._tableinfo := versions._info(tbl);
    rn text := (SELECT relname FROM pg_class WHERE oid = i.log);
BEGIN
    EXECUTE format('ALTER TABLE %s OWNER TO versions', i.log);
    EXECUTE format('REVOKE ALL ON %s FROM PUBLIC', i.log);
    EXECUTE format('GRANT SELECT ON %s TO pgvs_editor', i.log);
    -- pending edits per editor/object
    EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %s (project, %I, version_log_id) WHERE NOT commit',
                   left(rn, 50) || '_pending_idx', i.log, i.pkey);
    -- history per object
    EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %s (%I, revision) WHERE commit',
                   left(rn, 50) || '_hist_idx', i.log, i.pkey);
    -- checkout of a revision
    EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %s (revision, rev_to) WHERE commit',
                   left(rn, 50) || '_rev_idx', i.log);
    IF i.geom IS NOT NULL THEN
        EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON %s USING gist (%I)',
                       left(rn, 50) || '_geom_idx', i.log, i.geom);
    END IF;
END;
$$;

CREATE FUNCTION versions.pgvsinit(intable varchar)
    RETURNS boolean
    LANGUAGE plpgsql
    SECURITY INVOKER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    tbl regclass := versions._parse_table(intable);
    seq regclass;
BEGIN
    -- only the owner (or someone with grant option) can do this
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE, REFERENCES, TRIGGER ON %s TO versions', tbl);
    -- the view is created next to the table; works if the caller owns the schema
    IF NOT has_schema_privilege('versions', (SELECT relnamespace FROM pg_class WHERE oid = tbl), 'CREATE') THEN
        BEGIN
            EXECUTE format('GRANT USAGE, CREATE ON SCHEMA %s TO versions',
                           (SELECT relnamespace::regnamespace FROM pg_class WHERE oid = tbl));
        EXCEPTION WHEN insufficient_privilege THEN
            NULL;   -- reported with a clear message by _pgvsinit
        END;
    END IF;
    -- sequences of all columns (serial, identity, DEFAULT nextval)
    FOR seq IN SELECT DISTINCT versions._pkey_sequence(tbl, attname)
                 FROM pg_attribute
                WHERE attrelid = tbl AND attnum > 0 AND NOT attisdropped LOOP
        IF seq IS NOT NULL THEN
            EXECUTE format('GRANT USAGE, SELECT, UPDATE ON SEQUENCE %s TO versions', seq);
        END IF;
    END LOOP;
    RETURN versions._pgvsinit(tbl);
END;
$$;

-- ---------------------------------------------------------------------
-- pgvscheck('schema.table') -> conflicts of the editor's pending edits
--   An object conflicts when somebody committed it after the revision
--   the editor's change is based on.
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvscheck(intable varchar)
    RETURNS SETOF versions.conflicts
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i versions._tableinfo := versions._info(intable);
BEGIN
    RETURN QUERY EXECUTE format($q$
        WITH mine AS (
            SELECT DISTINCT ON (%2$I) %2$I AS k, systime, project, version_log_id,
                   min(base_revision) OVER (PARTITION BY %2$I) AS base
              FROM %1$s
             WHERE NOT commit AND project = $1
             ORDER BY %2$I, version_log_id DESC),
        theirs AS (
            SELECT DISTINCT ON (%2$I) %2$I AS k, systime, project, version_log_id, revision
              FROM %1$s
             WHERE commit AND %2$I IN (SELECT k FROM mine)
             ORDER BY %2$I, revision DESC, version_log_id DESC)
        SELECT m.k::bigint, m.systime, m.project::text, m.version_log_id,
               t.systime, t.project::text, t.version_log_id
          FROM mine m
          JOIN theirs t ON t.k = m.k
         WHERE t.revision > m.base
         ORDER BY m.k $q$, i.log, i.pkey)
    USING versions.pgvs_user();
END;
$$;

-- ---------------------------------------------------------------------
-- internal commit of the editor's pending changes
-- ---------------------------------------------------------------------
CREATE FUNCTION versions._commit(i versions._tableinfo, editor text, msg text, caller_path text)
    RETURNS bigint      -- new revision, NULL if nothing to commit
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    newrev  bigint;
    ins     name[] := versions._columns(i.tbl, 'insert');
    upd     name[] := versions._columns(i.tbl, 'update');
    setlist text;
    n       bigint;
BEGIN
    -- keep only the latest pending row per object
    EXECUTE format($q$
        DELETE FROM %1$s l
         WHERE NOT l.commit AND l.project = $1
           AND EXISTS (SELECT 1 FROM %1$s l2
                        WHERE NOT l2.commit AND l2.project = $1
                          AND l2.%2$I = l.%2$I
                          AND l2.version_log_id > l.version_log_id) $q$, i.log, i.pkey)
    USING editor;

    -- normalise the action against HEAD; drop insert+delete pairs
    EXECUTE format($q$
        DELETE FROM %1$s l
         WHERE NOT l.commit AND l.project = $1 AND l.action = 'delete'
           AND NOT EXISTS (SELECT 1 FROM %3$s o WHERE o.%2$I = l.%2$I) $q$,
        i.log, i.pkey, i.tbl)
    USING editor;
    EXECUTE format($q$
        UPDATE %1$s l
           SET action = CASE WHEN EXISTS (SELECT 1 FROM %3$s o WHERE o.%2$I = l.%2$I)
                             THEN 'update' ELSE 'insert' END
         WHERE NOT l.commit AND l.project = $1 AND l.action <> 'delete' $q$,
        i.log, i.pkey, i.tbl)
    USING editor;

    EXECUTE format('SELECT count(*) FROM %s WHERE NOT commit AND project = $1', i.log)
       INTO n USING editor;
    IF n = 0 THEN
        RETURN NULL;
    END IF;

    newrev := i.head + 1;

    -- apply to the table: real DELETE / INSERT / UPDATE (no delete+insert,
    -- so foreign keys, cascades and triggers behave correctly).
    -- Triggers and rules on the table run with the caller's search_path;
    -- all names below are schema qualified.
    PERFORM set_config('search_path', caller_path, true);
    EXECUTE format($q$
        DELETE FROM %1$s o
         USING %2$s l
         WHERE NOT l.commit AND l.project = $1 AND l.action = 'delete'
           AND o.%3$I = l.%3$I $q$, i.tbl, i.log, i.pkey)
    USING editor;

    SELECT string_agg(format('%I = EXCLUDED.%I', c, c), ', ') INTO setlist
      FROM unnest(upd) AS c;
    EXECUTE format($q$
        INSERT INTO %1$s AS o (%3$s) OVERRIDING SYSTEM VALUE
        SELECT %4$s FROM %2$s l
         WHERE NOT l.commit AND l.project = $1 AND l.action <> 'delete'
         ORDER BY l.version_log_id
        ON CONFLICT (%5$I) DO %6$s $q$,
        i.tbl, i.log,
        versions._collist(ins), versions._collist(ins, 'l'),
        i.pkey,
        CASE WHEN setlist IS NULL THEN 'NOTHING' ELSE 'UPDATE SET ' || setlist END)
    USING editor;
    PERFORM set_config('search_path', 'pg_catalog, pg_temp', true);

    -- close the validity of the previous states
    EXECUTE format($q$
        UPDATE %1$s h SET rev_to = $2
         WHERE h.commit AND h.rev_to IS NULL
           AND h.%2$I IN (SELECT %2$I FROM %1$s WHERE NOT commit AND project = $1) $q$,
        i.log, i.pkey)
    USING editor, newrev;

    EXECUTE format($q$
        UPDATE %s SET commit   = true,
                      revision = $2,
                      logmsg   = $3,
                      systime  = versions._now_ms(),
                      rev_to   = CASE WHEN action = 'delete' THEN $2 END
         WHERE NOT commit AND project = $1 $q$, i.log)
    USING editor, newrev, msg;

    UPDATE versions.version_tables SET head_revision = newrev
     WHERE version_table_id = i.version_table_id;
    INSERT INTO versions.version_tables_logmsg (version_table_id, revision, logmsg, systime, project)
    VALUES (i.version_table_id, newrev, msg, versions._now_ms(), editor);

    RETURN newrev;
END;
$$;

-- Serialise all writers of one versioned table and return fresh metadata
CREATE FUNCTION versions._lock(tbl regclass)
    RETURNS versions._tableinfo
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i versions._tableinfo := versions._info(tbl);
BEGIN
    PERFORM 1 FROM versions.version_tables
     WHERE version_table_id = i.version_table_id FOR UPDATE;
    RETURN versions._info(tbl);     -- head may have moved while waiting
END;
$$;

-- ---------------------------------------------------------------------
-- pgvscommit('schema.table', 'message')
--   Returns the conflicts and commits nothing if there are any.
-- ---------------------------------------------------------------------
-- No SET search_path here: the caller's path is handed to _commit for
-- triggers on the table. Every name in the body is schema qualified.
CREATE FUNCTION versions.pgvscommit(intable varchar, logmsg text DEFAULT NULL)
    RETURNS SETOF versions.conflicts
    LANGUAGE plpgsql
    SECURITY DEFINER
AS $$
DECLARE
    caller_path text := pg_catalog.current_setting('search_path');
    tbl    regclass := versions._parse_table(intable);
    i      versions._tableinfo;
    c      versions.conflicts;
    found_conflict boolean := false;
BEGIN
    i := versions._lock(tbl);
    IF NOT has_table_privilege(session_user, i.vw, 'INSERT, UPDATE, DELETE') THEN
        RAISE EXCEPTION 'pgvs: no right to edit %', i.vw USING ERRCODE = 'insufficient_privilege';
    END IF;

    FOR c IN SELECT * FROM versions.pgvscheck(intable) LOOP
        found_conflict := true;
        RETURN NEXT c;
    END LOOP;
    IF found_conflict THEN
        RAISE NOTICE 'pgvs: conflicts found, changes are not committed';
        RETURN;
    END IF;

    PERFORM versions._commit(i, versions.pgvs_user(),
                             coalesce(nullif(logmsg, ''), 'commit'), caller_path);
END;
$$;

-- ---------------------------------------------------------------------
-- pgvsmerge('schema.table', objectkey, project)
--   Resolves a conflict on one object:
--     project = me    -> my version wins (rebased onto HEAD)
--     project = other -> my pending change of this object is discarded
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvsmerge(intable varchar, objectkey bigint, targetproject varchar)
    RETURNS boolean
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i      versions._tableinfo := versions._lock(versions._parse_table(intable));
    editor text := versions.pgvs_user();
BEGIN
    IF targetproject = editor THEN
        EXECUTE format('UPDATE %s SET base_revision = $3 WHERE NOT commit AND project = $1 AND %I = $2',
                       i.log, i.pkey)
        USING editor, objectkey, i.head;
    ELSE
        EXECUTE format('DELETE FROM %s WHERE NOT commit AND project = $1 AND %I = $2',
                       i.log, i.pkey)
        USING editor, objectkey;
    END IF;
    RETURN true;
END;
$$;

-- ---------------------------------------------------------------------
-- pgvsrevert('schema.table') -> discard my pending changes, returns HEAD
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvsrevert(intable varchar)
    RETURNS bigint
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i versions._tableinfo := versions._info(intable);
BEGIN
    EXECUTE format('DELETE FROM %s WHERE NOT commit AND project = $1', i.log)
    USING versions.pgvs_user();
    RETURN i.head;
END;
$$;

-- ---------------------------------------------------------------------
-- pgvscheckout(NULL::schema.table, revision [, filter])
--   State of the table at a revision. Runs with the caller's rights.
--   The optional filter is an SQL condition on the columns (alias v).
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvscheckout(_in_table anyelement, revision bigint, extent text)
    RETURNS SETOF anyelement
    LANGUAGE plpgsql
    SECURITY INVOKER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    tbl regclass := pg_typeof(_in_table)::text::regclass;
    i   versions._tableinfo := versions._info(tbl);
BEGIN
    RETURN QUERY EXECUTE format($q$
        SELECT %s FROM %s v
         WHERE v.commit AND v.action <> 'delete'
           AND v.revision <= $1
           AND (v.rev_to IS NULL OR v.rev_to > $1)
           AND (%s) $q$,
        versions._collist(versions._columns(tbl, 'all'), 'v'),
        i.log, coalesce(nullif(extent, ''), 'true'))
    USING revision;
END;
$$;

CREATE FUNCTION versions.pgvscheckout(_in_table anyelement, revision bigint)
    RETURNS SETOF anyelement
    LANGUAGE sql
    SECURITY INVOKER
AS $$ SELECT * FROM versions.pgvscheckout(_in_table, revision, NULL) $$;

-- ---------------------------------------------------------------------
-- pgvsrollback('schema.table', revision)
--   Makes the state of <revision> the new HEAD (as a new revision;
--   nothing in the history is lost).
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvsrollback(intable varchar, revision bigint)
    RETURNS boolean
    LANGUAGE plpgsql
    SECURITY DEFINER
AS $$
DECLARE
    caller_path text := pg_catalog.current_setting('search_path');
    tbl    regclass := versions._parse_table(intable);
    i      versions._tableinfo := versions._lock(tbl);
    editor text := versions.pgvs_user();
    cols   name[] := versions._columns(tbl, 'all');
    pending bigint;
    target text;
BEGIN
    IF NOT has_table_privilege(session_user, i.vw, 'INSERT, UPDATE, DELETE') THEN
        RAISE EXCEPTION 'pgvs: no right to edit %', i.vw USING ERRCODE = 'insufficient_privilege';
    END IF;
    IF revision < 0 OR revision > i.head THEN
        RAISE EXCEPTION 'pgvs: revision % does not exist (HEAD is %)', revision, i.head;
    END IF;
    EXECUTE format('SELECT count(*) FROM %s WHERE NOT commit AND project = $1', i.log)
       INTO pending USING editor;
    IF pending > 0 THEN
        RAISE EXCEPTION 'pgvs: commit or revert your pending changes before a rollback';
    END IF;

    target := format($q$(SELECT %s FROM %s v WHERE v.commit AND v.action <> 'delete'
                          AND v.revision <= %s AND (v.rev_to IS NULL OR v.rev_to > %s))$q$,
                     versions._collist(cols, 'v'), i.log, revision, revision);

    -- objects to delete / insert / update as pending changes of the editor
    EXECUTE format($q$
        INSERT INTO %1$s (%3$s, action, project, systime, commit, base_revision)
        SELECT %4$s, 'delete', $1, versions._now_ms(), false, $2
          FROM %5$s o WHERE NOT EXISTS (SELECT 1 FROM %6$s t WHERE t.%2$I = o.%2$I) $q$,
        i.log, i.pkey, versions._collist(cols), versions._collist(cols, 'o'), i.tbl, target)
    USING editor, i.head;

    EXECUTE format($q$
        INSERT INTO %1$s (%3$s, action, project, systime, commit, base_revision)
        SELECT %4$s, 'update', $1, versions._now_ms(), false, $2
          FROM %5$s t
          LEFT JOIN %6$s o ON o.%2$I = t.%2$I
         WHERE o.%2$I IS NULL OR row(%7$s)::text IS DISTINCT FROM row(%4$s)::text $q$,
        i.log, i.pkey, versions._collist(cols), versions._collist(cols, 't'),
        target, i.tbl, versions._collist(cols, 'o'))
    USING editor, i.head;

    PERFORM versions._commit(i, editor, format('rollback to revision %s', revision), caller_path);
    RETURN true;
END;
$$;

-- ---------------------------------------------------------------------
-- pgvslogview('schema.table')
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvslogview(intable varchar)
    RETURNS SETOF versions.logview
    LANGUAGE sql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
    SELECT m.revision,
           to_timestamp(m.systime / 1000.0)::timestamp,
           m.logmsg::text,
           m.project::text
      FROM versions.version_tables_logmsg m
     WHERE m.version_table_id = (versions._info(intable)).version_table_id
     ORDER BY m.revision DESC
$$;

-- ---------------------------------------------------------------------
-- pgvsdrop('schema.table')
--   Removes versioning (view, log, metadata). The table stays.
--   Returns false if anybody still has pending changes.
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvsdrop(intable varchar)
    RETURNS boolean
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    tbl regclass := versions._parse_table(intable);
    i   versions._tableinfo;
    who text;
BEGIN
    PERFORM versions._assert_owner(tbl);
    i := versions._lock(tbl);
    EXECUTE format('SELECT string_agg(DISTINCT project, '', '') FROM %s WHERE NOT commit', i.log)
       INTO who;
    IF who IS NOT NULL THEN
        RAISE NOTICE 'pgvs: % has uncommitted changes of: %. Versioning is not removed.', tbl, who;
        RETURN false;
    END IF;
    EXECUTE (SELECT format('DROP VIEW IF EXISTS %I.%I, %I.%I',
                           version_view_schema, version_view_name || '_time',
                           version_view_schema, version_view_name)
               FROM versions.version_tables WHERE version_table_id = i.version_table_id);
    EXECUTE format('DROP TABLE %s', i.log);
    DELETE FROM versions.version_tables WHERE version_table_id = i.version_table_id;
    RETURN true;
END;
$$;

-- ---------------------------------------------------------------------
-- pgvsincrementalupdate('new.layer', 'versioned.layer')
--   Brings a versioned layer to the content of a new layer as pending
--   changes of the caller (commit afterwards). Objects are matched by
--   geometry and attributes; unchanged objects are kept.
--   Returns '{" n Objekte archiviert"," m Objekte neu eingefuegt",true}'
-- ---------------------------------------------------------------------
CREATE FUNCTION versions.pgvsincrementalupdate(in_new_layer varchar, in_old_layer varchar)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY INVOKER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    newt    regclass := versions._parse_table(in_new_layer);
    i       versions._tableinfo := versions._info(in_old_layer);
    newgeom name := versions._geom_column(newt);
    cmp     name[];
    missing text;
    oldkey  text;
    newkey  text;
    n_del   bigint;
    n_ins   bigint;
BEGIN
    IF i.geom IS NULL OR newgeom IS NULL THEN
        RAISE EXCEPTION 'pgvs: both layers need a geometry column';
    END IF;

    -- compared columns: everything except primary key, generated and
    -- identity columns and the geometry
    SELECT array_agg(a.attname ORDER BY a.attnum) INTO cmp
      FROM pg_attribute a
     WHERE a.attrelid = i.tbl AND a.attnum > 0 AND NOT a.attisdropped
       AND a.attgenerated = '' AND a.attidentity = ''
       AND a.attname NOT IN (i.pkey, i.geom);
    cmp := coalesce(cmp, '{}');

    SELECT string_agg(c, ', ') INTO missing
      FROM unnest(cmp) c
     WHERE NOT EXISTS (SELECT 1 FROM pg_attribute a
                        WHERE a.attrelid = newt AND a.attname = c AND NOT a.attisdropped);
    IF missing IS NOT NULL THEN
        RAISE EXCEPTION 'pgvs: % lacks the columns: %', newt, missing;
    END IF;

    SELECT format('md5(row(o.%I::text%s)::text)', i.geom,
                  coalesce(string_agg(format(', o.%I::text', c), ''), '')),
           format('md5(row(n.%I::text%s)::text)', newgeom,
                  coalesce(string_agg(format(', n.%I::text', c), ''), ''))
      INTO oldkey, newkey
      FROM unnest(cmp) c;

    EXECUTE format($q$
        DELETE FROM %1$s o
         WHERE NOT EXISTS (SELECT 1 FROM %2$s n WHERE %3$s = %4$s) $q$,
        i.vw, newt, newkey, oldkey);
    GET DIAGNOSTICS n_del = ROW_COUNT;

    EXECUTE format($q$
        INSERT INTO %1$s (%2$I %3$s)
        SELECT n.%4$I %5$s FROM %6$s n
         WHERE NOT EXISTS (SELECT 1 FROM %1$s o WHERE %7$s = %8$s) $q$,
        i.vw, i.geom,
        CASE WHEN cardinality(cmp) > 0 THEN ', ' || versions._collist(cmp) ELSE '' END,
        newgeom,
        CASE WHEN cardinality(cmp) > 0 THEN ', ' || versions._collist(cmp, 'n') ELSE '' END,
        newt, newkey, oldkey);
    GET DIAGNOSTICS n_ins = ROW_COUNT;

    RETURN ARRAY[format(' %s Objekte archiviert', n_del),
                 format(' %s Objekte neu eingefuegt', n_ins),
                 'true']::text;
END;
$$;

-- ---------------------------------------------------------------------
-- pgvsalter('schema.table', 'ALTER TABLE action')
--   Changes the structure of a versioned table and keeps the history.
--   The action is everything that follows "ALTER TABLE <table>", e.g.
--       ADD COLUMN bemerkung text
--       DROP COLUMN alt
--       ALTER COLUMN flaeche TYPE integer USING round(flaeche)
--       RENAME COLUMN name TO bezeichnung
--   It runs with the caller's rights (owner of the table) and the
--   caller's search_path. Nobody may have uncommitted changes.
--   Log columns are matched by column number, so renames and type
--   changes are recognised without parsing the statement.
--   Added columns are NULL in the history; dropped columns are removed
--   from the log. The current state in the log is taken from the table,
--   so the HEAD checkout always equals the table.
-- ---------------------------------------------------------------------
CREATE FUNCTION versions._pgvsalter_begin(tbl regclass)
    RETURNS jsonb
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i   versions._tableinfo;
    who text;
    snap jsonb;
BEGIN
    PERFORM versions._assert_owner(tbl);
    i := versions._lock(tbl);
    EXECUTE format('SELECT string_agg(DISTINCT project, '', '') FROM %s WHERE NOT commit', i.log)
       INTO who;
    IF who IS NOT NULL THEN
        RAISE EXCEPTION 'pgvs: % has uncommitted changes of: %. Commit or revert them before changing the structure.',
            tbl, who;
    END IF;

    SELECT jsonb_build_object(
               'relname', c.relname,
               'nspname', n.nspname,
               'cols', coalesce(jsonb_agg(jsonb_build_object(
                           'attnum', a.attnum,
                           'name',   a.attname,
                           'type',   format_type(a.atttypid, a.atttypmod))
                         ORDER BY a.attnum) FILTER (WHERE a.attnum IS NOT NULL), '[]'))
      INTO snap
      FROM pg_class c
      JOIN pg_namespace n ON n.oid = c.relnamespace
      LEFT JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
     WHERE c.oid = tbl
     GROUP BY c.relname, n.nspname;

    -- views depend on the columns
    EXECUTE (SELECT format('DROP VIEW IF EXISTS %I.%I, %I.%I',
                           version_view_schema, version_view_name || '_time',
                           version_view_schema, version_view_name)
               FROM versions.version_tables WHERE version_table_id = i.version_table_id);
    RETURN snap;
END;
$$;

CREATE FUNCTION versions._pgvsalter_finish(tbl regclass, snap jsonb, ddl text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    i       versions._tableinfo;
    vid     bigint;
    ns      name;
    rn      name;
    old     record;
    cur     record;
    changed name[] := '{}';
    pk      name;
    geom    name;
    setlist text;
BEGIN
    SELECT n.nspname, c.relname INTO ns, rn
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
     WHERE c.oid = tbl;
    IF ns <> snap ->> 'nspname' OR rn <> snap ->> 'relname' THEN
        RAISE EXCEPTION 'pgvs: renaming or moving a versioned table is not supported (pgvsdrop, rename, pgvsinit)';
    END IF;

    SELECT version_table_id INTO vid FROM versions.version_tables
     WHERE version_table_schema = ns AND version_table_name = rn;

    IF EXISTS (SELECT 1 FROM pg_attribute
                WHERE attrelid = tbl AND attnum > 0 AND NOT attisdropped
                  AND attname IN ('version_log_id', 'action', 'project', 'systime', 'revision',
                                  'logmsg', 'commit', 'base_revision', 'rev_to',
                                  'rownum', 'start_time', 'end_time')) THEN
        RAISE EXCEPTION 'pgvs: the new structure uses a column name reserved by pgvs';
    END IF;

    -- primary key and geometry may have been renamed
    pk   := versions._pkey(tbl);
    geom := versions._geom_column(tbl);
    UPDATE versions.version_tables
       SET version_view_pkey = pk, version_view_geometry_column = geom
     WHERE version_table_id = vid;
    i := versions._info(tbl);
    IF i.seq IS NULL THEN
        RAISE EXCEPTION 'pgvs: primary key %.% has no sequence anymore', tbl, pk;
    END IF;

    -- dropped and renamed / retyped columns
    FOR old IN SELECT (c ->> 'attnum')::int AS attnum, c ->> 'name' AS name, c ->> 'type' AS type
                 FROM jsonb_array_elements(snap -> 'cols') c LOOP
        SELECT a.attname AS name, format_type(a.atttypid, a.atttypmod) AS type INTO cur
          FROM pg_attribute a
         WHERE a.attrelid = tbl AND a.attnum = old.attnum AND NOT a.attisdropped;
        IF NOT FOUND THEN
            EXECUTE format('ALTER TABLE %s DROP COLUMN %I', i.log, old.name);
            CONTINUE;
        END IF;
        IF cur.name <> old.name THEN
            EXECUTE format('ALTER TABLE %s RENAME COLUMN %I TO %I', i.log, old.name, cur.name);
        END IF;
        IF cur.type <> old.type THEN
            BEGIN
                EXECUTE format('ALTER TABLE %s ALTER COLUMN %I TYPE %s USING %I::%s',
                               i.log, cur.name, cur.type, cur.name, cur.type);
            EXCEPTION WHEN OTHERS THEN
                -- history values that cannot be cast become NULL
                EXECUTE format('ALTER TABLE %s ALTER COLUMN %I TYPE %s USING NULL',
                               i.log, cur.name, cur.type);
                RAISE NOTICE 'pgvs: history of column % could not be converted to % and was set to NULL',
                    cur.name, cur.type;
            END;
            changed := changed || cur.name;
        END IF;
    END LOOP;

    -- added columns (no constraints in the log: history rows stay NULL)
    FOR cur IN SELECT a.attname AS name, format_type(a.atttypid, a.atttypmod) AS type
                 FROM pg_attribute a
                WHERE a.attrelid = tbl AND a.attnum > 0 AND NOT a.attisdropped
                  AND a.attnum NOT IN (SELECT (c ->> 'attnum')::int
                                         FROM jsonb_array_elements(snap -> 'cols') c)
                ORDER BY a.attnum LOOP
        EXECUTE format('ALTER TABLE %s ADD COLUMN %I %s', i.log, cur.name, cur.type);
        changed := changed || cur.name;
    END LOOP;

    -- current state in the log = table (defaults of new columns,
    -- USING expressions of type changes)
    IF cardinality(changed) > 0 THEN
        SELECT string_agg(format('%I = o.%I', c, c), ', ') INTO setlist FROM unnest(changed) c;
        EXECUTE format($q$
            UPDATE %1$s l SET %2$s
              FROM %3$s o
             WHERE l.%4$I = o.%4$I AND l.commit AND l.rev_to IS NULL AND l.action <> 'delete' $q$,
            i.log, setlist, tbl, pk);
    END IF;

    PERFORM versions._create_log_indexes(tbl);
    PERFORM versions._build_views(tbl);

    INSERT INTO versions.version_tags (version_table_id, revision, tag_text)
    VALUES (vid, i.head, left('schema change: ' || ddl, 200))
    ON CONFLICT DO NOTHING;
END;
$$;

-- No SET search_path: the statement is the caller's and is resolved with
-- the caller's path. Every other name is schema qualified.
CREATE FUNCTION versions.pgvsalter(intable varchar, ddl text)
    RETURNS boolean
    LANGUAGE plpgsql
    SECURITY INVOKER
AS $$
DECLARE
    tbl  regclass := versions._parse_table(intable);
    snap jsonb;
    seq  regclass;
BEGIN
    IF ddl IS NULL OR pg_catalog.btrim(ddl) = '' THEN
        RAISE EXCEPTION 'pgvs: no ALTER TABLE action given';
    END IF;
    snap := versions._pgvsalter_begin(tbl);

    EXECUTE pg_catalog.format('ALTER TABLE %s %s', tbl, ddl);

    -- new serial / identity columns: hand their sequences to "versions"
    FOR seq IN SELECT DISTINCT versions._pkey_sequence(tbl, a.attname)
                 FROM pg_catalog.pg_attribute a
                WHERE a.attrelid = tbl AND a.attnum > 0 AND NOT a.attisdropped LOOP
        IF seq IS NOT NULL THEN
            EXECUTE pg_catalog.format('GRANT USAGE, SELECT, UPDATE ON SEQUENCE %s TO versions', seq);
        END IF;
    END LOOP;

    PERFORM versions._pgvsalter_finish(tbl, snap, ddl);
    RETURN true;
END;
$$;

-- ---------------------------------------------------------------------
-- compatibility helpers used by older clients
-- ---------------------------------------------------------------------
CREATE FUNCTION versions._primarykey(intable varchar, OUT pkey_column varchar, OUT success boolean)
    LANGUAGE sql STABLE
AS $$ SELECT versions._pkey(versions._parse_table(intable))::varchar, true $$;

CREATE FUNCTION versions._hasserial(intable varchar)
    RETURNS boolean
    LANGUAGE plpgsql STABLE
AS $$
DECLARE
    tbl regclass := versions._parse_table(intable);
BEGIN
    IF versions._pkey_sequence(tbl, versions._pkey(tbl)) IS NULL THEN
        RAISE EXCEPTION 'pgvs: table % has no serial or identity primary key', tbl;
    END IF;
    RETURN true;
END;
$$;

CREATE FUNCTION versions.pgvsupdatecheck(revision varchar)
    RETURNS boolean LANGUAGE sql IMMUTABLE
AS $$ SELECT true $$;

-- =====================================================================
-- 8. Upgrade of tables versioned with pgvs 2.x
-- =====================================================================
CREATE FUNCTION versions._upgrade_table(vid bigint)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    vt   versions.version_tables%ROWTYPE;
    tbl  regclass;
    log  regclass;
    pk   name;
    head bigint;
    con  name;
    rn   name;
BEGIN
    SELECT * INTO vt FROM versions.version_tables WHERE version_table_id = vid;
    tbl := to_regclass(format('%I.%I', vt.version_table_schema, vt.version_table_name));
    log := to_regclass(format('versions.%I',
                              vt.version_table_schema || '_' || vt.version_table_name || '_version_log'));
    IF tbl IS NULL OR log IS NULL THEN
        RAISE WARNING 'pgvs upgrade: %.% skipped (table or log missing)',
            vt.version_table_schema, vt.version_table_name;
        RETURN;
    END IF;
    pk := vt.version_view_pkey;

    -- already 3.x?
    IF EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = log AND attname = 'rev_to' AND NOT attisdropped) THEN
        PERFORM versions._create_log_indexes(tbl);
        PERFORM versions._build_views(tbl);
        RETURN;
    END IF;

    -- views depend on the log table
    EXECUTE format('DROP VIEW IF EXISTS %I.%I', vt.version_view_schema, vt.version_view_name || '_time');
    EXECUTE format('DROP VIEW IF EXISTS %I.%I', vt.version_view_schema, vt.version_view_name);

    -- old primary key (pk, project, systime, action) -> version_log_id
    SELECT conname INTO con FROM pg_constraint WHERE conrelid = log AND contype = 'p';
    IF con IS NOT NULL THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', log, con);
    END IF;
    EXECUTE format('ALTER TABLE %s ALTER COLUMN %I DROP DEFAULT', log, pk);
    EXECUTE format($q$
        ALTER TABLE %s
            ADD COLUMN base_revision bigint,
            ADD COLUMN rev_to bigint,
            ALTER COLUMN action  TYPE varchar,
            ALTER COLUMN project TYPE varchar,
            ALTER COLUMN systime TYPE bigint USING systime::bigint,
            ALTER COLUMN revision TYPE bigint USING revision::bigint,
            ALTER COLUMN commit SET DEFAULT false,
            ALTER COLUMN project DROP DEFAULT,
            ALTER COLUMN systime DROP DEFAULT,
            ADD PRIMARY KEY (version_log_id) $q$, log);

    -- validity of the committed history
    EXECUTE format($q$
        UPDATE %1$s l SET rev_to = x.nxt
          FROM (SELECT version_log_id,
                       CASE WHEN action = 'delete' THEN revision
                            ELSE lead(revision) OVER (PARTITION BY %2$I ORDER BY revision, version_log_id)
                       END AS nxt
                  FROM %1$s WHERE commit) x
         WHERE x.version_log_id = l.version_log_id $q$, log, pk);

    EXECUTE format('SELECT coalesce(max(revision), 0) FROM %s WHERE commit', log) INTO head;
    UPDATE versions.version_tables SET head_revision = head WHERE version_table_id = vid;

    -- pending edits: based on the last revision committed before them
    EXECUTE format($q$
        UPDATE %1$s l SET base_revision = coalesce(
            (SELECT max(c.revision) FROM %1$s c WHERE c.commit AND c.systime <= p.first_edit), 0)
          FROM (SELECT project, %2$I AS k, min(systime) AS first_edit
                  FROM %1$s WHERE NOT commit GROUP BY project, %2$I) p
         WHERE NOT l.commit AND l.project = p.project AND l.%2$I = p.k $q$, log, pk);

    -- old per-table sequences are no longer used
    EXECUTE format('DROP SEQUENCE IF EXISTS versions.%I',
                   vt.version_table_schema || '_' || vt.version_table_name || '_revision_seq');
    EXECUTE format('DROP SEQUENCE IF EXISTS versions.%I',
                   vt.version_table_schema || '_' || vt.version_table_name || '_version_log_' || pk || '_seq');

    -- drop old indexes, they are replaced
    FOR rn IN SELECT c.relname FROM pg_index x JOIN pg_class c ON c.oid = x.indexrelid
               WHERE x.indrelid = log AND NOT x.indisprimary LOOP
        EXECUTE format('DROP INDEX versions.%I', rn);
    END LOOP;

    -- revision 0 logmsg for tables created by very old releases
    INSERT INTO versions.version_tables_logmsg (version_table_id, revision, logmsg, systime, project)
    SELECT vid, 0, 'initial commit revision 0', min(systime), min(project)
      FROM versions.version_tables_logmsg
     WHERE version_table_id = vid
    HAVING NOT bool_or(revision = 0);

    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE, REFERENCES, TRIGGER ON %s TO versions', tbl);

    -- 2.x took new keys from its own sequence; make sure the table's
    -- sequence is beyond every key ever used
    DECLARE
        seq  regclass := versions._pkey_sequence(tbl, pk);
        s2   regclass;
        maxk bigint;
    BEGIN
        FOR s2 IN SELECT DISTINCT versions._pkey_sequence(tbl, attname)
                    FROM pg_attribute
                   WHERE attrelid = tbl AND attnum > 0 AND NOT attisdropped LOOP
            IF s2 IS NOT NULL THEN
                EXECUTE format('GRANT USAGE, SELECT, UPDATE ON SEQUENCE %s TO versions', s2);
            END IF;
        END LOOP;
        IF seq IS NOT NULL THEN
            EXECUTE format('SELECT greatest((SELECT max(%1$I) FROM %2$s), (SELECT max(%1$I) FROM %3$s))',
                           pk, tbl, log) INTO maxk;
            IF maxk IS NOT NULL THEN
                PERFORM setval(seq, greatest(maxk, (SELECT last_value FROM pg_sequences
                                                     WHERE format('%I.%I', schemaname, sequencename)::regclass = seq)));
            END IF;
            EXECUTE format('GRANT USAGE, SELECT, UPDATE ON SEQUENCE %s TO versions', seq);
        END IF;
    END;

    PERFORM versions._create_log_indexes(tbl);
    PERFORM versions._build_views(tbl);
END;
$$;

DO $$
DECLARE
    v bigint;
BEGIN
    FOR v IN SELECT version_table_id FROM versions.version_tables ORDER BY 1 LOOP
        PERFORM versions._upgrade_table(v);
    END LOOP;
END
$$;

-- =====================================================================
-- 9. Ownership and execute rights of all functions
-- =====================================================================
DO $$
DECLARE
    f record;
BEGIN
    FOR f IN
        SELECT p.oid::regprocedure AS sig, p.proname
          FROM pg_proc p
         WHERE p.pronamespace = 'versions'::regnamespace
    LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO versions', f.sig);
        EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f.sig);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO pgvs_editor', f.sig);
    END LOOP;
END
$$;

COMMIT;
