-- Heroku-like source: the app role owns the database and its tables but is
-- not a superuser. Extensions are installed by the platform (superuser),
-- some into Heroku's heroku_ext schema.
CREATE ROLE app LOGIN PASSWORD 'app:pass';   -- ':' on purpose: preflight warns
ALTER DATABASE app OWNER TO app;
ALTER SCHEMA public OWNER TO app;

CREATE SCHEMA heroku_ext;
GRANT USAGE ON SCHEMA heroku_ext TO app;
CREATE EXTENSION pgcrypto WITH SCHEMA heroku_ext;
CREATE EXTENSION citext WITH SCHEMA public;
CREATE EXTENSION pg_trgm WITH SCHEMA public;
-- Test extensions (test/extensions). Render lacks pgm_heroku_only, and nothing
-- uses it: preflight warns and Load schema skips it. pgm_needs_seg requires
-- seg, which sorts after it: Load schema must create seg first.
CREATE EXTENSION pgm_heroku_only WITH SCHEMA heroku_ext;
CREATE EXTENSION pgm_needs_seg WITH SCHEMA public CASCADE;
-- The PostGIS stand-in (test/extensions), in public as on Heroku databases
-- from before heroku_ext: the app role can't put triggers on its
-- spatial_ref_sys, so pg-migrate must leave the table out. One custom SRID,
-- which preflight must offer to add on Render.
CREATE EXTENSION postgis WITH SCHEMA public;
INSERT INTO public.spatial_ref_sys (srid, auth_name, auth_srid, srtext, proj4text)
VALUES (910001, 'pgm', 910001, 'LOCAL_CS["pg-migrate''s test grid"]', '+proj=tmerc +lat_0=-23.55 +lon_0=-46.633 +units=m');

CREATE SCHEMA billing AUTHORIZATION app;
