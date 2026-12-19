# ArcGIS in Outride

Status: optional, key-gated, OFF by default. Worldwide.
Added Dec 14, 2026; expanded same day per Jeremy (worldwide,
not US-only).

## Basemap styles (raster tiles, all worldwide per Esri docs)
Imagery, Outdoor/Topographic, Terrain Hillshade, Hillshade
Dark, Streets, Dark Gray — Settings → MAP TILE SOURCE.
Detail/label density varies by region; styles render globally.
Attribution "Powered by Esri" + contributors shown with layer.

## Services (same key, privileges listed)
- Elevation: premium:user:elevation (worldwide points)
- Geocoding: premium:user:geocode:temporary — UNSTORED
  (forStorage=false); results display-only, never saved.
- Routing: premium:user:networkanalysis:routing (worldwide
  road network where Esri has coverage).

## Keyless floor
OpenStreetMap Standard = worldwide fallback (default).
USGS Imagery/Topo = US ONLY, labeled as such; never the
worldwide fallback. Without a key no Esri request is made.

## What Jeremy supplies
Free ArcGIS Location Platform account + API key credential
with basemaps/elevation/geocode-not-stored/routing
privileges; paste in Settings → ARCGIS API KEY (secure
storage only). Free tiers per Esri pricing checked Dec 14,
2026: 2M basemap tiles/mo, 20k unstored geocodes, 20k
routes, 50k elevation points.

## Wired into UI + commands (Dec 15, 2026)
- Settings → ArcGIS tools panel under the key field:
  ELEVATION HERE (defended point; needs GPS origin),
  GEOCODE PLACE, ROUTE TO PLACE (from defended point).
  Status line shows KEY SAVED / OFF. Uses only the saved
  secure-storage key — paste + Save first.
- Chat/voice commands (deterministic parser, explicit
  phrases only, so ambient speech never spends quota):
  "elevation here", "where is <place>" / "geocode <place>",
  "route to <place>" / "directions to <place>".
- Errors are honest: no key (no request sent), no GPS
  origin, no match, or Esri's own error message (ArcGIS
  HTTP-200 error objects are treated as errors).
- Geocode results display-only in both paths, never saved.
