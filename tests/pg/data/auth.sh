#!/bin/bash
# A user per password method pg_check tries: md5, cleartext, trust, and a
# SCRAM one with a non-ASCII name and password (bench, the image's own, is
# SCRAM too). Their pg_hba lines go first, ahead of the image's.
set -e
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" <<'SQL'
SET password_encryption = 'md5';
CREATE USER md5user PASSWORD 'md5pass';
SET password_encryption = 'scram-sha-256';
CREATE USER plainuser PASSWORD 'plainpass';
CREATE USER trustuser;
CREATE USER "ünï" PASSWORD 'pä ss,=word';
GRANT SELECT ON ALL TABLES IN SCHEMA public TO md5user, plainuser, trustuser, "ünï";
SQL
sed -i '1i host all md5user all md5\nhost all plainuser all password\nhost all trustuser all trust' "$PGDATA/pg_hba.conf"
