import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { env } from "cloudflare:test";
import { journalJams, recordVehicleFixes, watchPlaces, JAM_CONFIG_DEFAULTS } from "../src/lib/jamDetector";
import { DROPOUT_RESET_MS } from "../src/lib/jam/config";
import { runSweepTick } from "../src/lib/sweep";
import { setFlag } from "../src/lib/featureFlags";
import { getAllLines } from "../src/lib/gtfsData";
import type { ArrivalDto } from "../src/types";

// Jam watch (2026-11-30): the sweep looks first at places where a tram stands;
// a tram back from a dropout starts its freeze again; the journal keeps where a
// jam stood.

const NOW = Date.UTC(2026, 6, 14, 10, 0, 0); // daytime in Belgrade

async function tramLine() {
  const tram = (await getAllLines(env)).find((l) => l.vehicle_type === "tram");
  if (!tram) throw new Error("no tram line in fixture GTFS");
  return { line: tram.line, routeId: tram.route_id };
}

async function seedFix(r: { garage: string; line: string; dir: string | null; lat: number; lon: number; movedSecsAgo: number; seenSecsAgo?: number }) {
  await env.STIGLA_ANALYTICS_DB.prepare(
    `INSERT INTO vehicle_fixes
       (garage_no, line, direction_route_id, vehicle_type, lat, lon, stops_remaining, moved_at, seen_at, board_at)
     VALUES (?1,?2,?3,'tram',?4,?5,5,?6,?7,?6)`,
  )
    .bind(r.garage, r.line, r.dir, r.lat, r.lon, NOW - r.movedSecsAgo * 1000, NOW - (r.seenSecsAgo ?? 0) * 1000)
    .run();
}

function collectingCtx() {
  const tasks: Promise<unknown>[] = [];
  return { ctx: { waitUntil: (p: Promise<unknown>) => void tasks.push(p) }, settle: () => Promise.all(tasks) };
}

beforeEach(async () => {
  await env.STIGLA_ANALYTICS_DB.prepare("DELETE FROM vehicle_fixes").run();
  await env.STIGLA_ANALYTICS_DB.prepare("DELETE FROM sweep_state").run();
  await env.STIGLA_KV.delete("flag:analytics_sweep");
  await env.STIGLA_KV.delete("flag:upstream_budget");
  await env.STIGLA_KV.delete("config:sweep_interval_day_seconds");
});
afterEach(() => vi.unstubAllGlobals());

describe("watchPlaces", () => {
  it("watches the stop ahead of a tram standing mid-line", async () => {
    const { line, routeId } = await tramLine();
    await seedFix({ garage: "P80201", line, dir: routeId, lat: 44.812, lon: 20.472, movedSecsAgo: 120 });
    const places = await watchPlaces(env, NOW);
    expect(places).toHaveLength(1);
    expect(places[0].line).toBe(line);
    expect(places[0].stopId).toBeTruthy();
    expect(places[0].frozenSecs).toBeGreaterThanOrEqual(120);
  });

  it("ignores a short stop and a stall older than the watch window", async () => {
    const { line, routeId } = await tramLine();
    await seedFix({ garage: "P80201", line, dir: routeId, lat: 44.812, lon: 20.472, movedSecsAgo: 30 });
    await seedFix({ garage: "P80202", line, dir: routeId, lat: 44.82, lon: 20.48, movedSecsAgo: 25 * 60, seenSecsAgo: 25 * 60 });
    expect(await watchPlaces(env, NOW)).toEqual([]);
  });
});

describe("recordVehicleFixes — dropout", () => {
  it("a tram back after a dropout starts its freeze again", async () => {
    const a: ArrivalDto = {
      line: "7", vehicle_type: "tram", eta_minutes: 1, stops_remaining: 4, route_id: "r",
      direction_route_id: "r", gps: { lat: 44.8, lon: 20.46 }, garage_no: "P80200", heading: null,
    };
    await recordVehicleFixes(env, NOW, [a], NOW);
    const back = NOW + DROPOUT_RESET_MS + 60_000; // unseen for longer than the dropout window
    await recordVehicleFixes(env, back, [a], back);
    const f = await env.STIGLA_ANALYTICS_DB.prepare("SELECT moved_at, seen_at FROM vehicle_fixes").first<{ moved_at: number; seen_at: number }>();
    expect(f).toEqual({ moved_at: back, seen_at: back });
  });

  it("a stuck tram seen only every few minutes keeps its freeze", async () => {
    const a: ArrivalDto = {
      line: "7", vehicle_type: "tram", eta_minutes: 1, stops_remaining: 4, route_id: "r",
      direction_route_id: "r", gps: { lat: 44.8, lon: 20.46 }, garage_no: "P80200", heading: null,
    };
    await recordVehicleFixes(env, NOW, [a], NOW);
    for (const m of [4, 8, 12]) {
      const t = NOW + m * 60_000;
      await recordVehicleFixes(env, t, [a], t);
    }
    const f = await env.STIGLA_ANALYTICS_DB.prepare("SELECT moved_at FROM vehicle_fixes").first<{ moved_at: number }>();
    expect(f!.moved_at).toBe(NOW);
  });
});

describe("journalJams — place", () => {
  it("records where the jam stood (lead tram's fix + nearest stop)", async () => {
    const { line, routeId } = await tramLine();
    await setFlag(env, "jam_detection_show", true);
    for (let i = 0; i < 10; i++) {
      await seedFix({ garage: `MOVE${i}`, line: "99", dir: null, lat: 44.8 + i * 0.001, lon: 20.45 + i * 0.001, movedSecsAgo: 5 });
    }
    const t = JAM_CONFIG_DEFAULTS.tCluster;
    await seedFix({ garage: "P80201", line, dir: routeId, lat: 44.812, lon: 20.472, movedSecsAgo: t + 20 });
    await seedFix({ garage: "P80202", line, dir: routeId, lat: 44.8123, lon: 20.4723, movedSecsAgo: t + 50 });
    expect(await journalJams(env, NOW)).toBe(1);
    const p = await env.STIGLA_ANALYTICS_DB.prepare("SELECT * FROM jam_journal_place").first<{ lat: number; lon: number; stop_id: string | null; frozen_secs: number }>();
    expect(p).toMatchObject({ lat: 44.8123, lon: 20.4723, frozen_secs: t + 50 });
    expect(p!.stop_id).toBeTruthy();
  });
});

describe("trolleybuses (2026-11-30)", () => {
  it("records trolleybus-line fixes and reports a trolleybus jam", async () => {
    const trolley = (await getAllLines(env)).find((l) => l.vehicle_type === "trolleybus");
    if (!trolley) return; // fixture without a trolleybus line
    const a: ArrivalDto = {
      line: trolley.line, vehicle_type: "trolleybus", eta_minutes: 1, stops_remaining: 4, route_id: trolley.route_id,
      direction_route_id: trolley.route_id, gps: { lat: 44.8, lon: 20.46 }, garage_no: "P82050", heading: null,
    };
    await recordVehicleFixes(env, NOW, [a], NOW);
    const n = await env.STIGLA_ANALYTICS_DB.prepare("SELECT COUNT(*) AS n FROM vehicle_fixes").first<{ n: number }>();
    expect(n!.n).toBe(1);

    await env.STIGLA_ANALYTICS_DB.prepare("DELETE FROM vehicle_fixes").run();
    for (let i = 0; i < 10; i++) {
      await seedFix({ garage: `MOVE${i}`, line: "99", dir: null, lat: 44.8 + i * 0.001, lon: 20.45 + i * 0.001, movedSecsAgo: 5 });
    }
    const t = JAM_CONFIG_DEFAULTS.tCluster;
    await seedFix({ garage: "P82051", line: trolley.line, dir: trolley.route_id, lat: 44.812, lon: 20.472, movedSecsAgo: t + 20 });
    await seedFix({ garage: "P82052", line: trolley.line, dir: trolley.route_id, lat: 44.8123, lon: 20.4723, movedSecsAgo: t + 50 });
    const { computeJams } = await import("../src/lib/jamDetector");
    const res = await computeJams(env, NOW);
    expect(res.jams.map((j) => j.line)).toContain(trolley.line);
  });

  it("still ignores bus lines", async () => {
    const bus = (await getAllLines(env)).find((l) => l.vehicle_type === "bus");
    if (!bus) return;
    const a: ArrivalDto = {
      line: bus.line, vehicle_type: "bus", eta_minutes: 1, stops_remaining: 4, route_id: bus.route_id,
      direction_route_id: bus.route_id, gps: { lat: 44.8, lon: 20.46 }, garage_no: "P90050", heading: null,
    };
    await recordVehicleFixes(env, NOW, [a], NOW);
    const n = await env.STIGLA_ANALYTICS_DB.prepare("SELECT COUNT(*) AS n FROM vehicle_fixes").first<{ n: number }>();
    expect(n!.n).toBe(0);
  });
});

describe("runSweepTick — jam watch", () => {
  it("fetches the watched stop first and advances the rotation only by what it used", async () => {
    const { line, routeId } = await tramLine();
    await setFlag(env, "analytics_sweep", true);
    await setFlag(env, "analytics_collect", true);
    await env.STIGLA_KV.put("config:sweep_interval_day_seconds", "20"); // 3 per tick
    await seedFix({ garage: "P80201", line, dir: routeId, lat: 44.812, lon: 20.472, movedSecsAgo: 120 });
    vi.stubGlobal("fetch", () => Promise.reject(new Error("no upstream")));
    const { ctx, settle } = collectingCtx();
    const r = await runSweepTick(env, ctx, new Date(NOW));
    await settle();
    expect(r.reason).toBe("day-active");
    expect(r.watched).toHaveLength(1);
    const cursor = await env.STIGLA_ANALYTICS_DB.prepare("SELECT value FROM sweep_state WHERE key = 'cursor'").first<{ value: string }>();
    expect(cursor?.value).toBe("2"); // 3 slots: 1 watched + 2 rotation
  });
});
