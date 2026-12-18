-- The three migrations the relicense rewrote.
--
-- Every applied migration is checked against the checksum the ledger recorded
-- when it ran, and mutastructura reports a file whose bytes changed since as a
-- migration that needs attention.  The move to MIT rewrote the headers of the
-- three migrations that came before it and changed nothing else in them, so a
-- database that was made before the relicense -- by any deployment, and by this
-- one in April and October -- has three rows whose checksum no longer names the
-- file in front of it.  `maak migrate' still applies, but the check can never
-- pass, and every run says so.
--
-- Realigning the checksum is what `mutastructura repair' does for this case:
-- the file as it now stands is knowingly accepted.  Done here, once, inside the
-- transaction every migration runs in, a deployment needs no operator with a
-- sqlite3 shell and a checksum to paste, and a database made after this file
-- already has these values, so the statements write what is there.

UPDATE "migrations_history" SET "checksum" = '1d18d055f0cdce83e8b2976aa1e06d2573769ef44dd1554f6b3dae11499739c4' WHERE "name" = '2026-04-14_13:32:00_init_pingwing_schema.sql';
UPDATE "migrations_history" SET "checksum" = '3bcea84d9d26753213ff5b629b326277391af4445ba6912661f7267e323374f4' WHERE "name" = '2026-10-14_12:00:00_add_task_last_error.sql';
UPDATE "migrations_history" SET "checksum" = 'ea4eac38f5de67191cd5483bd3a2b935822ef92e1c2236995152a66485b072dc' WHERE "name" = '2026-10-14_13:00:00_unescape_task_text.sql';
