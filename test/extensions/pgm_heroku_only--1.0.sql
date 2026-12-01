\echo Use "CREATE EXTENSION pgm_heroku_only" to load this file. \quit
CREATE FUNCTION pgm_heroku_only() RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT 'heroku only' $$;
