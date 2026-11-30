// Tram-jam detection, split by job under ./jam/. This barrel keeps the old import path.
export { FIX_HEARTBEAT_MS, FROZEN_MOVE_M, JAM_CONFIG_DEFAULTS, JAM_DOWNSTREAM_HORIZON_S_DEFAULT, downstreamStopCount, garageVehicleType } from "./jam/config";
export type { JamConfig } from "./jam/config";
export { recordVehicleFixes } from "./jam/fixes";
export type { VehicleFixRow } from "./jam/fixes";
export type { JamDto, JamVehicleDto, JamsResponse, LatLon, SubstitutionDto } from "./jam/types";
export { computeJams } from "./jam/compute";
export { ensurePlaceTable, journalJams } from "./jam/journal";
export { MAX_WATCH_STOPS, WATCH_MAX_FROZEN_S, WATCH_MIN_FROZEN_S, watchPlaces } from "./jam/watch";
export type { WatchPlace } from "./jam/watch";
