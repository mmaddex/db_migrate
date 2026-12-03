\echo Use "CREATE EXTENSION postgis" to load this file. \quit
-- PostGIS's spatial_ref_sys as PostGIS creates it: the coordinate systems it
-- ships (two here), SELECT for everyone, and the filter it registers for the
-- rows it didn't ship, which pg_dump uses to dump custom SRIDs. Like
-- PostGIS's, the filter spans lines.
CREATE TABLE spatial_ref_sys (
  srid integer NOT NULL PRIMARY KEY CHECK (srid > 0 AND srid <= 998999),
  auth_name varchar(256),
  auth_srid integer,
  srtext varchar(2048),
  proj4text varchar(2048)
);
INSERT INTO spatial_ref_sys VALUES
  (3857, 'EPSG', 3857, 'PROJCS["WGS 84 / Pseudo-Mercator"]', '+proj=merc +a=6378137 +b=6378137 +units=m +no_defs'),
  (4326, 'EPSG', 4326, 'GEOGCS["WGS 84"]', '+proj=longlat +datum=WGS84 +no_defs');
GRANT SELECT ON spatial_ref_sys TO PUBLIC;
SELECT pg_catalog.pg_extension_config_dump('spatial_ref_sys', 'WHERE NOT (
srid BETWEEN 3857 AND 3857
OR srid BETWEEN 4326 AND 4326
)');
