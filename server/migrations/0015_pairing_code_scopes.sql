-- A pairing code can carry the scopes of the token it pairs, so a client that only reads and
-- writes (Atrium) can pair the next device with no more than it holds itself. NULL is a full
-- device token, as every code made before this migration and every code made without scopes.
-- Forward only, like every migration here: an older server does not start on the migrated
-- database, and the backup from update.sh is the way back.
ALTER TABLE pairing_codes ADD COLUMN scopes TEXT;
