\echo Use "CREATE EXTENSION pgm_needs_seg" to load this file. \quit
CREATE FUNCTION pgm_seg_size(seg) RETURNS real LANGUAGE sql IMMUTABLE AS $$ SELECT seg_size($1) $$;
