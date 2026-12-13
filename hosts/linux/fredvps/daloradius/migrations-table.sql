-- Which daloRADIUS SQL migrations have been applied to this database.
-- Upstream ships migrations as loose files with no record of their own; see
-- the daloradius-migrate service in ./default.nix.
CREATE TABLE IF NOT EXISTS daloradius_migrations (
  name VARCHAR(255) NOT NULL PRIMARY KEY,
  sha256 CHAR(64) NOT NULL,
  applied_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
