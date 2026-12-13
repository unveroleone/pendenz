-- A pairing code can carry the scopes of the token it pairs, so a client that only reads and
-- writes (Atrium) can pair the next device with no more than it holds itself. NULL is a full
-- device token, as every code made before this migration and every code made without scopes.
-- `token_id` is the token that made the code: a code pairs only while that token still works,
-- so revoking or expiring it voids the codes it made. NULL for the command line and local mode.
-- Codes still open when this runs are removed: their maker is not known, so revoking it could not
-- void them, and a code lives ten minutes anyway.
-- Forward only, like every migration here: an older server does not start on the migrated
-- database, and the backup from update.sh is the way back.
ALTER TABLE pairing_codes ADD COLUMN scopes TEXT;
ALTER TABLE pairing_codes ADD COLUMN token_id TEXT REFERENCES tokens(id);
DELETE FROM pairing_codes;
