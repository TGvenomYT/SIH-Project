// Shared distance helper — ported from poc-dashboard/src/cluster.js (same math,
// this file just isn't doing client-side cluster DETECTION anymore since that
// moved server-side into fl_detect_stillness_clusters(); see project/db/schema.sql).
export function haversineMeters(a, b) {
  const R = 6371000;
  const toRad = (d) => (d * Math.PI) / 180;
  const dLat = toRad(b.lat - a.lat);
  const dLng = toRad(b.lng - a.lng);
  const lat1 = toRad(a.lat);
  const lat2 = toRad(b.lat);
  const h = Math.sin(dLat / 2) ** 2 + Math.cos(lat1) * Math.cos(lat2) * Math.sin(dLng / 2) ** 2;
  return 2 * R * Math.asin(Math.sqrt(h));
}

// GeoJSON stores coordinates as [lng, lat]; Leaflet wants [lat, lng].
// Getting that backwards silently draws the polygon somewhere in the
// wrong hemisphere instead of erroring, so the swap lives in exactly one
// place. Holes are dropped: a hazard area drawn slightly too large is the
// safe direction to be wrong in.
export function geoJsonOuterRings(geojson) {
  if (!geojson) return [];
  const geometry = geojson.geometry ?? geojson;
  const coords = geometry.coordinates;
  if (!Array.isArray(coords)) return [];

  const toRing = (raw) =>
    Array.isArray(raw)
      ? raw
          .filter((pt) => Array.isArray(pt) && Number.isFinite(pt[0]) && Number.isFinite(pt[1]))
          .map((pt) => [pt[1], pt[0]])
      : [];

  if (geometry.type === 'Polygon') {
    const ring = toRing(coords[0]);
    return ring.length >= 3 ? [ring] : [];
  }
  if (geometry.type === 'MultiPolygon') {
    return coords.map((poly) => toRing(poly?.[0])).filter((ring) => ring.length >= 3);
  }
  return [];
}

/// Leaflet [lat, lng] vertices -> a closed GeoJSON Polygon.
export function ringToGeoJsonPolygon(points) {
  const ring = points.map(([lat, lng]) => [lng, lat]);
  const [firstLng, firstLat] = ring[0];
  const [lastLng, lastLat] = ring[ring.length - 1];
  if (firstLng !== lastLng || firstLat !== lastLat) ring.push([firstLng, firstLat]);
  return { type: 'Polygon', coordinates: [ring] };
}
