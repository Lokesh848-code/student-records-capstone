-- One-time database initialization script for Student Records.
-- Run as the RDS master user (rds_admin) over an SSM port-forwarding tunnel.
-- Pass the limited user password via psql variable (-v app_password='...')
-- so no plaintext password is ever stored in this file or in shell history.

\set ON_ERROR_STOP on

-- 1. Create the application table (owned by rds_admin, NOT by student_app).
CREATE TABLE IF NOT EXISTS students (
    id           BIGSERIAL PRIMARY KEY,
    student_code VARCHAR(32)  NOT NULL UNIQUE,
    full_name    VARCHAR(120) NOT NULL,
    program      VARCHAR(120) NOT NULL,
    created_at   TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

-- 2. Create the least-privilege application role (no superuser, no DDL, no CREATEDB).
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'student_app') THEN
        CREATE ROLE student_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION;
    END IF;
END
$$;

-- Set/rotate the password supplied via psql -v app_password=...
ALTER ROLE student_app WITH PASSWORD :'app_password';

-- 3. Restrict privileges strictly to what the web app needs (DML only).
REVOKE ALL ON DATABASE student_records FROM PUBLIC;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;

GRANT CONNECT ON DATABASE student_records TO student_app;
GRANT USAGE ON SCHEMA public TO student_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE students TO student_app;
GRANT USAGE, SELECT ON SEQUENCE students_id_seq TO student_app;

-- Confirm role flags and table grants.
SELECT rolname, rolsuper, rolcreatedb, rolcreaterole, rolcanlogin
FROM pg_roles
WHERE rolname = 'student_app';

SELECT grantee, table_name, privilege_type
FROM information_schema.role_table_grants
WHERE grantee = 'student_app'
ORDER BY table_name, privilege_type;
