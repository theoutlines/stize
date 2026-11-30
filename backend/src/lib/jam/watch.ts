import type { Env } from "../../env";
import { haversineDistanceMeters } from "../haversine";
import { getAllLines, getRouteShape } from "../gtfsData";
import { isAtTerminal } from "./compute";
import { WIRED_TYPES } from "./config";
import { VehicleFixRow } from "./fixes";

// Jam watch: point the sweep at the places where a tram has started to stand.
//
// The detector only knows where a tram is when the board of some stop near it is
// refreshed, and the sweep visits ~160 stops in rotation, so a tram that stops
// mid-line can go unseen for many minutes: its freeze age is then measured from
// the last movement we happened to see, and it can drop out of the recent set
// altogether. While a tram looks stalled (WATCH_MIN_FROZEN_S, below the jam
// threshold) the sweep spends its slots on the stop just ahead of it instead of
// the rotation, so its freeze is timed to the minute. Same upstream budget, the
// requests just go where something is happening.

/** A tram standing this long (not at a terminal) is worth watching. */
export const WATCH_MIN_FROZEN_S = 90;
/** Stop watching a place after this long: a stall this old is either a jam the
 *  journal has, or a vehicle that left service. */
export const WATCH_MAX_FROZEN_S = 20 * 60;
/** At most this many places at once, so the city rotation never stalls for long. */
export const MAX_WATCH_STOPS = 3;

export interface WatchPlace {
  stopId: string;
  line: string;
  directionRouteId: string | null;
  frozenSecs: number;
}

/**
 * The stop ahead of `p` on the direction's ordered stops (the next stop's board
 * lists the approaching tram), or the nearest stop when it is the last one.
 */
export async function stopAhead(
  env: Env,
  directionRouteId: string | null,
  p: { lat: number; lon: number },
): Promise<string | null> {
  if (!directionRouteId) return null;
  const shape = await getRouteShape(env, directionRouteId);
  if (!shape || shape.stops.length === 0) return null;
  const stops = [...shape.stops].sort((a, b) => a.seq - b.seq);
  let best = 0;
  let bestD = Infinity;
  for (let i = 0; i < stops.length; i++) {
    const d = haversineDistanceMeters(p, stops[i]);
    if (d < bestD) {
      bestD = d;
      best = i;
    }
  }
  return stops[Math.min(stops.length - 1, best + 1)].stop_id;
}

/** The nearest stop of the direction to `p` (for the journal's place). */
export async function nearestStop(
  env: Env,
  directionRouteId: string | null,
  p: { lat: number; lon: number },
): Promise<string | null> {
  if (!directionRouteId) return null;
  const shape = await getRouteShape(env, directionRouteId);
  if (!shape || shape.stops.length === 0) return null;
  let bestId: string | null = null;
  let bestD = Infinity;
  for (const s of shape.stops) {
    const d = haversineDistanceMeters(p, s);
    if (d < bestD) {
      bestD = d;
      bestId = s.stop_id;
    }
  }
  return bestId;
}

/**
 * Places to watch right now: per line+direction, the stop ahead of its longest-
 * standing tram, longest stall first, capped. Reads only the trams seen within
 * the watch window (indexed on seen_at). Best-effort: an empty list on any doubt.
 */
export async function watchPlaces(env: Env, now: number): Promise<WatchPlace[]> {
  const rows = (
    await env.STIGLA_ANALYTICS_DB.prepare(
      `SELECT garage_no, line, direction_route_id, vehicle_type, lat, lon, stops_remaining, moved_at, seen_at, board_at
         FROM vehicle_fixes WHERE seen_at >= ?1 AND moved_at <= ?2 AND moved_at >= ?3`,
    )
      .bind(now - WATCH_MAX_FROZEN_S * 1000, now - WATCH_MIN_FROZEN_S * 1000, now - WATCH_MAX_FROZEN_S * 1000)
      .all<VehicleFixRow>()
  ).results;
  if (rows.length === 0) return [];

  const tramLines = new Set( // tram + trolleybus lines (WIRED_TYPES)
    (await getAllLines(env)).filter((l) => WIRED_TYPES.has(l.vehicle_type)).map((l) => l.line),
  );
  const byDir = new Map<string, VehicleFixRow & { frozenSecs: number }>();
  for (const r of rows) {
    if (!tramLines.has(r.line)) continue;
    if (await isAtTerminal(env, r)) continue;
    const frozenSecs = Math.floor((now - r.moved_at) / 1000);
    const key = `${r.line}|${r.direction_route_id ?? ""}`;
    const prev = byDir.get(key);
    if (!prev || frozenSecs > prev.frozenSecs) byDir.set(key, { ...r, frozenSecs });
  }

  const places: WatchPlace[] = [];
  const seenStops = new Set<string>();
  for (const r of [...byDir.values()].sort((a, b) => b.frozenSecs - a.frozenSecs)) {
    const stopId = await stopAhead(env, r.direction_route_id, r);
    if (!stopId || seenStops.has(stopId)) continue;
    seenStops.add(stopId);
    places.push({ stopId, line: r.line, directionRouteId: r.direction_route_id, frozenSecs: r.frozenSecs });
    if (places.length >= MAX_WATCH_STOPS) break;
  }
  return places;
}
