import type { Env } from "../../env";
import { computeJams } from "./compute";
import { nearestStop } from "./watch";

// journalJams: the minute cron's record of active jams.

/**
 * Record the jams the detector shows right now into `jam_journal` (one upsert per
 * active jam). Called from the minute cron every 5 minutes while
 * `jam_detection_show` is on. Returns how many jams were recorded.
 */
// Where each journalled jam stood: the longest-standing tram's fix and its nearest
// stop, kept at the jam's peak freeze. A separate table so it needs no manual
// migration (created here if missing; migrations-analytics/0014 mirrors it).
// 1 written row per active jam per 5 minutes, nothing when the city flows.
const PLACE_DDL = `CREATE TABLE IF NOT EXISTS jam_journal_place (
  day TEXT NOT NULL,
  line TEXT NOT NULL,
  direction_route_id TEXT NOT NULL DEFAULT '',
  lat REAL NOT NULL,
  lon REAL NOT NULL,
  stop_id TEXT,
  frozen_secs INTEGER NOT NULL,
  at INTEGER NOT NULL,
  PRIMARY KEY (day, line, direction_route_id)
) WITHOUT ROWID`;
let placeTableReady = false;

export async function ensurePlaceTable(env: Env): Promise<void> {
  if (placeTableReady) return;
  await env.STIGLA_ANALYTICS_DB.prepare(PLACE_DDL).run();
  placeTableReady = true;
}

export async function journalJams(env: Env, now: number): Promise<number> {
  const { jams, feed_healthy } = await computeJams(env, now);
  if (!feed_healthy || jams.length === 0) return 0;
  const day = new Date(now).toISOString().slice(0, 10);
  const at = Math.floor(now / 1000);
  await env.STIGLA_ANALYTICS_DB.batch(
    jams.map((j) =>
      env.STIGLA_ANALYTICS_DB.prepare(
        `INSERT INTO jam_journal (day, line, direction_route_id, first_at, last_at, max_vehicles, max_frozen_secs, has_substitute)
         VALUES (?1, ?2, ?3, ?4, ?4, ?5, ?6, ?7)
         ON CONFLICT(day, line, direction_route_id) DO UPDATE SET
           last_at = excluded.last_at,
           max_vehicles = MAX(max_vehicles, excluded.max_vehicles),
           max_frozen_secs = MAX(max_frozen_secs, excluded.max_frozen_secs),
           has_substitute = MAX(has_substitute, excluded.has_substitute)`,
      ).bind(
        day,
        j.line,
        j.direction_route_id ?? "",
        at,
        j.vehicles.length,
        Math.round(j.frozen_secs),
        j.has_substitute ? 1 : 0,
      ),
    ),
  );
  try {
    await ensurePlaceTable(env);
    const places = await Promise.all(
      jams.map(async (j) => {
        const lead = j.vehicles.reduce((a, b) => (b.frozen_secs > a.frozen_secs ? b : a));
        return { j, lead, stopId: await nearestStop(env, j.direction_route_id, lead) };
      }),
    );
    await env.STIGLA_ANALYTICS_DB.batch(
      places.map(({ j, lead, stopId }) =>
        env.STIGLA_ANALYTICS_DB.prepare(
          `INSERT INTO jam_journal_place (day, line, direction_route_id, lat, lon, stop_id, frozen_secs, at)
           VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
           ON CONFLICT(day, line, direction_route_id) DO UPDATE SET
             lat = excluded.lat, lon = excluded.lon, stop_id = excluded.stop_id,
             frozen_secs = excluded.frozen_secs, at = excluded.at
           WHERE excluded.frozen_secs >= jam_journal_place.frozen_secs`,
        ).bind(day, j.line, j.direction_route_id ?? "", lead.lat, lead.lon, stopId, Math.round(lead.frozen_secs), at),
      ),
    );
  } catch (e) {
    console.warn("jam journal: place not recorded", e);
  }
  return jams.length;
}
