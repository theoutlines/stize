-- Where each journalled jam stood (2026-11-30): the longest-standing tram's fix
-- and its nearest stop at the jam's peak freeze, so a journal entry can be told
-- apart (mid-line stall, depot, terminal). The worker also creates this table
-- itself (CREATE TABLE IF NOT EXISTS in lib/jam/journal.ts), so applying this
-- file by hand is optional. 1 written row per active jam per 5 minutes.
CREATE TABLE IF NOT EXISTS jam_journal_place (
  day TEXT NOT NULL,
  line TEXT NOT NULL,
  direction_route_id TEXT NOT NULL DEFAULT '',
  lat REAL NOT NULL,
  lon REAL NOT NULL,
  stop_id TEXT,
  frozen_secs INTEGER NOT NULL,
  at INTEGER NOT NULL,
  PRIMARY KEY (day, line, direction_route_id)
) WITHOUT ROWID;
