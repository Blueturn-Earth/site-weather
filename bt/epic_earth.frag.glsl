#version 300 es

// Copyright 2025 Blueturn - Michael Boccara. 
// Licensed under CC BY-NC-SA 4.0.
// See https://creativecommons.org/licenses/by-nc-sa/4.0/

precision highp float;

uniform vec3 iResolution;
uniform sampler2D texEarthGround;
uniform sampler2D texEarthLights;

in vec2 vertUV;
out vec4 fragColor;

#define Pi 3.14159265359
#define d2r(a) ((a)*180.0/Pi)
#define RGB(r,g,b) pow(vec3(float(r), float(g), float(b))/255.0, vec3(2.22))

#define R0 1.0000	// Nomralized Earth radius (6360 km)
#define R1 1.0094	// Atmosphere radius (6420 km) 

uniform vec2 pivotScreenCoord;
uniform bool showZoomCircle;
uniform float zoomCircleRadius;
uniform vec2 pivotLatLonDeg;
uniform float devicePixelRatio;

struct EPICImageInfo
{
    sampler2D texture;
    bool hasData; 
    bool hasTexture; 
    mat3 centroid_matrix;
    float earth_radius;
    float time_sec;
    float mix01;
};
uniform EPICImageInfo epicImage[2];
uniform EPICImageInfo curr_epicImage;
uniform float mixBmEpic;
uniform bool zoomActive;
uniform float zoomFactor;
uniform float mapFactor;
uniform float earthClipMargin;
uniform EPICImageInfo pivot_epicImage;

// Free / GEO camera (view_matrix replaces curr centroid for globe projection).
uniform mat3 view_matrix;
uniform float cam_distance;   // Earth radii; large ≈ orthographic
uniform float eye_offset;     // stereo: eye x in view space (Earth radii); 0 = single view
uniform float eye_focus_z;    // stereo / quilt: depth (Earth radii, toward the viewer) of the plane every eye sees in the same place; 0 = the Earth's centre
uniform vec3 sun_dir;         // unit sun direction in ground space
uniform float camera_blend;   // 0 = DSCVR lock, 1 = free GEO
// Half-width of the day/night soft edge in cos(sun) space (~radians near the terminator).
uniform float terminator_width;
uniform float city_lights_gain;
// Live cloud map (equirect RGBA, same coords as Blue Marble); 0 = off.
uniform sampler2D texEarthClouds;
// Two cloud maps blended by clouds_swap (weight of texEarthClouds): time
// interpolation between archive frames, or live old → new crossfade.
uniform sampler2D texEarthCloudsPrev;
uniform float clouds_swap;
uniform float clouds_mix;
// Per slot (x: texEarthCloudsPrev, y: texEarthClouds), 1: the map is grey, the alpha of the cloud map alone (EUMETSAT archive videos,
// a one-channel texture): the map is rebuilt from it, colour 127 + alpha / 2 as in Matt Eason's RGBA maps.
uniform vec2 clouds_grey;
// 1: the "cloud" maps are Matt's finished day composites (Blue Marble + clouds + shadows, opaque RGB), drawn as is:
// no Blue Marble mix, no cloud shadow of ours; the cloud amount (shading, lights, glint) is read from the colour.
uniform float clouds_composite;
// Water mask of each cloud map (matteason specular.jpg, white = sea, clouds
// excluded), blended by clouds_swap like the clouds. Black when a cloud map
// has none (archive frames).
uniform sampler2D texEarthSpecular;
uniform sampler2D texEarthSpecularPrev;
// 8K detail of the map in one slot (clouds/eumetsat_tiles.js): the 512 px tiles of the 8192 x 4096 map that are on screen, each in the cell
// of the detail texture given by its column and row modulo DETAIL_CELLS (so a pan only loads the tiles that come into view).
// clouds_detail_cells[cell] is the tile number + 1 that cell holds (column + 16 x row), 0 for none: a tile not there shows the slot's map.
uniform sampler2D texEarthCloudsDetail;
uniform sampler2D texEarthSpecularDetail;
// The slot (0: texEarthCloudsPrev, 1: texEarthClouds) whose map the detail is of; -1: none.
uniform float clouds_detail_slot;
// 1: the detail is grey (like clouds_grey); 1: it has the water mask too.
uniform float clouds_detail_grey;
uniform float clouds_detail_specular;
uniform float clouds_detail_cells[32];
// Sun glint on Blue Marble water; 0 = off.
uniform float glint_gain;
// 0..1: grade Blue Marble + live clouds toward the EPIC camera look
// (paler, less saturated, limb darkening + haze).
uniform float epic_look;
// Night-side EPIC: free-camera dim factor (default 0.11); DSCOVR lift when > 0.
uniform float night_epic_dim;
uniform float night_epic_lift;
/** 1 = fast (playback), 2 = 2×2 supersample (paused / still). */
uniform int earth_aa;

// Fully-zoomed map scale (true ground km at the pivot latitude per physical inch).
const float MAP_ZOOM_KM_PER_INCH = 1000.0;
const float MAP_ZOOM_CSS_PX_PER_INCH = 96.0;
const float EARTH_RADIUS_KM = 6371.0;

vec2 fragCoordToUV(vec2 fragCoord)
{
   return (2.0 * fragCoord-iResolution.xy) / min(iResolution.x, iResolution.y)
    // top-down
    * vec2(1., -1.);
}

vec2 CalcBlueMarbleCoordsRound(in vec3 groundNormal)
{
    float lon = atan(- groundNormal.z, groundNormal.x);
    float lat = atan(length(groundNormal.xz), - groundNormal.y);
    return vec2(lon / (2.0 * Pi), lat / Pi);
}

// The full map spans 360° of longitude across the width, once (no repeat), at the same
// scale in y. Up to 2:1 (portrait, square, narrow landscape) it is Mercator, which fills the
// height; wider, equirectangular, the poles cropped to ±180°/aspect of latitude.
float mapAspect()
{
    return iResolution.x / iResolution.y;
}

bool useMercatorMap()
{
    return mapAspect() < 2.0;
}

// Half the full map's height in projected radians (Mercator Y or latitude): π/aspect.
// At aspect=2 it is π/2 and both projections show the whole world.
float mercatorYMax()
{
    return Pi / mapAspect();
}

// map_uv in [0,1] x [-1,0] across the screen (north at top → south at bottom).
vec2 ComputeMapUv(in vec2 fragCoord)
{
    return vec2(fragCoord.x / iResolution.x, fragCoord.y / iResolution.y * -1.0);
}

vec2 MapUvToLonLat(in vec2 uv)
{
    float lonRad = uv.x * 2.0 * Pi;
    float projY = (uv.y + 0.5) * 2.0 * mercatorYMax();
    float latRad = useMercatorMap() ? atan(sinh(projY)) : projY;
    return vec2(lonRad, latRad);
}

// Geographic lat/lon (degrees) → ground normal (matches gCalcLatLonNorthRotationMatrix Z axis).
vec3 GeoLatLonDegToGroundNormal(vec2 latLonDeg)
{
    float lat = latLonDeg.x * Pi / 180.0;
    float lon = latLonDeg.y * Pi / 180.0;
    return vec3(
        -cos(lat) * cos(lon),
        -sin(lat),
        cos(lat) * sin(lon));
}

// Vertical projection of the map, as latitude of a projected Y (radians at the longitude's
// scale): p = 0 equirectangular, 1 Mercator, in between a blend, increasing in Y for any p.
float ProjYToLat(float projY, float p)
{
    return mix(projY, atan(sinh(projY)), p);
}

// Inverse of ProjYToLat (Newton; |lat| ≤ 85°). Matches latToProjY in bt/utils.js.
float LatToProjY(float lat, float p)
{
    float y = mix(lat, atanh(sin(lat)), p);
    for (int i = 0; i < 6; i++)
        y -= (ProjYToLat(y, p) - lat) / ((1.0 - p) + p / cosh(y));
    return y;
}

// The zoom's share of Mercator: none on the unzoomed equirectangular map, all of it from
// MAP_ZOOM_MERCATOR_BLEND of the zoom on, smoothly, both ways. Already Mercator up to 2:1.
const float MAP_ZOOM_MERCATOR_BLEND = 0.25;
float MapZoomProjection(float t)
{
    return useMercatorMap() ? 1.0 : smoothstep(0.0, MAP_ZOOM_MERCATOR_BLEND, t);
}

// Pivot's position (DOM px, Y-down) on the unzoomed map, on the world copy nearest
// pivotScreenCoord. Matches mapPivotScreenCoord in bt/utils.js.
vec2 MapScreenOfPivot()
{
    float geoLat = clamp(pivotLatLonDeg.x * Pi / 180.0, -1.48352986, 1.48352986);
    float u = fract(pivotLatLonDeg.y / 360.0 + 0.5);
    float fragX = u * iResolution.x;
    fragX += iResolution.x * floor((pivotScreenCoord.x - fragX) / iResolution.x + 0.5);
    float projY = LatToProjY(geoLat, useMercatorMap() ? 1.0 : 0.0);
    return vec2(fragX, 0.5 * iResolution.y - projY * iResolution.x / (2.0 * Pi));
}

// Zoomed map around the pivot, north-up. t = zoomBlend: the scale goes from the full map's
// (360° across the width: zooming out stops there, no repeat) to MAP_ZOOM_KM_PER_INCH at the
// pivot latitude, the pivot from its spot on the full map to pivotScreenCoord, and the
// projection to Mercator (MapZoomProjection). Screen positions are lerped like overlays
// (bt/utils.js mapZoomFrame): anchor and inverse scale are the lerps of the two ends.
// Returns geographic (lon, lat) radians, lon unwrapped past ±π.
vec2 MapZoomLonLat(vec2 fragCoord, float t)
{
    float latRad = clamp(pivotLatLonDeg.x * Pi / 180.0, -1.48352986, 1.48352986);
    float cosLat = max(abs(cos(latRad)), 0.08); // ≥ cos(85°) — avoid huge sec(lat) near poles
    float pixelsPerInch = MAP_ZOOM_CSS_PX_PER_INCH * max(devicePixelRatio, 1e-3);
    float groundKmPerPixel = MAP_ZOOM_KM_PER_INCH / pixelsPerInch;
    float zoomedRadPerPixel = (groundKmPerPixel / cosLat) / EARTH_RADIUS_KM;
    float mapRadPerPixel = 2.0 * Pi / iResolution.x;
    float radPerPixel = 1.0 / ((1.0 - t) / mapRadPerPixel + t / zoomedRadPerPixel);
    float p = MapZoomProjection(t);

    vec2 anchor = mix(MapScreenOfPivot(), pivotScreenCoord, t);
    vec2 delta = (fragCoord - vec2(anchor.x, iResolution.y - anchor.y)) * radPerPixel;
    // Clamped where sinh() stays finite in mediump/highp.
    float projY = clamp(LatToProjY(latRad, p) + delta.y, -8.0, 8.0);
    float lat = clamp(ProjYToLat(projY, p), -0.5 * Pi, 0.5 * Pi);
    return vec2(pivotLatLonDeg.y * Pi / 180.0 + delta.x, lat);
}

// Blue Marble is equirectangular. y in [0, 1] (0 = the texture's top row): the textures
// clamp in y, so a negative y would sample their edge row only.
vec2 CalcBlueMarbleCoordsMap(in vec2 uv)
{
    vec2 lonLat = MapUvToLonLat(uv);
    return vec2(fract(uv.x), lonLat.y / Pi + 0.5);
}

// Per-sample caches: bmCoords is fixed within one Render(), but clouds and the
// water mask are read by several helpers (BM, glint, terminator lights).
bool gCloudsValid;
vec4 gClouds;
bool gWaterValid;
float gWater;

// Cloud map at any coords (uncached): the shadow reads it away from bmCoords.
vec4 CloudsTexel(in vec4 t, in float grey)
{
    return grey > 0.5 ? vec4(vec3(0.5 + 0.5 * t.r), t.r) : t;
}

const vec2 DETAIL_TILES = vec2(16.0, 8.0);  // 8K tiles across, down
const vec2 DETAIL_CELLS = vec2(8.0, 4.0);  // tiles the detail texture holds across, down
const float DETAIL_TILE_PX = 512.0;

// Detail texture coords of an equirect point, x < 0 when its tile is not loaded.
vec2 DetailCoords(in vec2 coords)
{
    vec2 g = vec2(fract(coords.x), clamp(coords.y, 0.0, 0.99999)) * DETAIL_TILES;
    vec2 tile = floor(g);
    vec2 cell = mod(tile, DETAIL_CELLS);
    if (clouds_detail_cells[int(cell.x + cell.y * DETAIL_CELLS.x)] != tile.x + tile.y * DETAIL_TILES.x + 1.0)
        return vec2(-1.0);
    // Half a texel in from the cell's edges: the next cell holds another part of the map.
    vec2 local = clamp(g - tile, 0.5 / DETAIL_TILE_PX, 1.0 - 0.5 / DETAIL_TILE_PX);
    return (cell + local) / DETAIL_CELLS;
}

// A slot's cloud map at coords, from the 8K detail where it has the tile.
vec4 CloudsSlotAt(in sampler2D tex, in float slot, in float grey, in vec2 coords)
{
    if (clouds_detail_slot == slot) {
        vec2 d = DetailCoords(coords);
        if (d.x >= 0.0)
            return CloudsTexel(texture(texEarthCloudsDetail, d), clouds_detail_grey);
    }
    return CloudsTexel(texture(tex, coords), grey);
}

float WaterSlotAt(in sampler2D tex, in float slot, in vec2 coords)
{
    if (clouds_detail_slot == slot && clouds_detail_specular > 0.5) {
        vec2 d = DetailCoords(coords);
        if (d.x >= 0.0)
            return texture(texEarthSpecularDetail, d).r;
    }
    return texture(tex, coords).r;
}

vec4 SampleCloudsAt(in vec2 coords)
{
    vec4 curr = CloudsSlotAt(texEarthClouds, 1.0, clouds_grey.y, coords);
    return clouds_swap >= 1.0
        ? curr
        : mix(CloudsSlotAt(texEarthCloudsPrev, 0.0, clouds_grey.x, coords), curr, clouds_swap);
}

vec4 SampleClouds(in vec2 bmCoords)
{
    if (gCloudsValid)
        return gClouds;
    gClouds = SampleCloudsAt(bmCoords);
    gCloudsValid = true;
    return gClouds;
}

// Water mask (1 = sea, 0 = land or cloud) matching the cloud maps on screen.
float SampleWater(in vec2 bmCoords)
{
    if (clouds_mix <= 0.0)
        return 0.0;
    if (!gWaterValid) {
        float curr = WaterSlotAt(texEarthSpecular, 1.0, bmCoords);
        gWater = clouds_swap >= 1.0
            ? curr
            : mix(WaterSlotAt(texEarthSpecularPrev, 0.0, bmCoords), curr, clouds_swap);
        gWaterValid = true;
    }
    return gWater;
}

// EPIC look, fitted against a real EPIC frame vs the EUMETSAT composite of
// nearly the same cloud state (2026-10-04 22:36 / 10-05 00:00 UTC).
// EPIC is paler and less saturated: thick cloud 0.91 → 0.79, clear sea
// (0.14,0.19,0.33) → (0.15,0.19,0.27), strong limb darkening + grey-blue haze.
const float EPIC_SAT = 0.95;          // global saturation
const float EPIC_GAIN = 0.92;        // global brightness
const float EPIC_GROUND_SAT = 0.90;   // extra on BM ocean
// BM ocean is a darker, purpler navy than EPIC's teal-ish blue (clear sea, same
// disc area: EPIC ≈ (51,62,77) vs BM ≈ (41,47,69) /255): lift it, red and green most.
const vec3 EPIC_SEA_GAIN = vec3(1.37, 1.37, 1.11);
// BM land vs clear-sky EPIC land (Sahara 10-04 10:00, Amazon 15:24 UTC):
// deserts browner/orange, forests darker olive. Red-biased gain keeps
// chroma (a pure median fit desaturated land to grey). Land via the water mask.
const float EPIC_LAND_SAT = 0.70;
const vec3 EPIC_LAND_GAIN = vec3(0.80, 0.66, 0.53);
const float EPIC_CLOUD_ALPHA_POW = 1.8; // thin EUMETSAT cirrus too opaque
const float EPIC_LIMB_POW = 0.67;     // col *= cos(sun)^k (≈ mu at DSCOVR phase)
const vec3 EPIC_HAZE = vec3(0.28, 0.31, 0.36); // in-scatter at grazing view
const float EPIC_HAZE_POW = 2.35;     // haze *= (1 - mu)^p
// EPIC whites/sea are warmer than EUMETSAT's cool blue-white.
const vec3 EPIC_WARM = vec3(1.03, 1.01, 0.96);

vec3 Saturate(vec3 c, float s)
{
    float l = (c.r + c.g + c.b) / 3.0;
    return vec3(l) + (c - vec3(l)) * s;
}

// Blue Marble sample with mip selection that survives the longitude seam. Where
// bmCoords.x wraps it jumps by ~1, so its plain derivatives pick the smallest mip
// and draw a line. The wrap sits at a different place per projection, so take the
// gradients of whichever of three equivalent (REPEAT) longitudes is continuous here:
//   x               globe: atan()/2π ∈ [-0.5, 0.5] jumps at ±0.5 (meridian 0), fine at 0
//   fract(x)        continuous across ±0.5 (globe), jumps at 0
//   fract(x + 0.5)  continuous across 0 / 1 (map mode: fract(uv.x))
vec3 SampleGround(in vec2 bmCoords)
{
    vec2 dx = dFdx(bmCoords);
    vec2 dy = dFdy(bmCoords);
    float best = abs(dx.x) + abs(dy.x);

    vec2 wrapped = vec2(fract(bmCoords.x), bmCoords.y);
    vec2 dxW = dFdx(wrapped);
    vec2 dyW = dFdy(wrapped);
    float w = abs(dxW.x) + abs(dyW.x);
    if (w < best) {
        best = w;
        dx = dxW;
        dy = dyW;
    }

    vec2 shifted = vec2(fract(bmCoords.x + 0.5), bmCoords.y);
    vec2 dxS = dFdx(shifted);
    vec2 dyS = dFdy(shifted);
    if (abs(dxS.x) + abs(dyS.x) < best) {
        dx = dxS;
        dy = dyS;
    }
    return textureGrad(texEarthGround, bmCoords, dx, dy).rgb;
}

// Cloud shadow on the ground. Clouds sit cloud_height_km up (Settings, 0-50 km,
// 0 = off; real clouds are 1-10 km, so the shadow lands only a few cloud-map pixels from
// the cloud, more toward the terminator): the ground point is shadowed when the
// cloud at the sun ray's hit on that shell is opaque.
uniform float cloud_height_km;
const float CLOUD_SHADOW_STRENGTH = 0.45;      // darkening under fully opaque cloud
// Cap near the terminator (no smear), as a multiple of the height (≈ 85° sun zenith).
const float CLOUD_SHADOW_MAX_OFFSET_PER_HEIGHT = 12.0;

// Inverse of CalcBlueMarbleCoordsRound: ground normal of a Blue Marble texel
// (globe, zoom and map all end in these texture coords).
vec3 BmCoordsToNormal(in vec2 bm)
{
    float lon = bm.x * 2.0 * Pi;
    float colat = clamp(bm.y, 0.0, 1.0) * Pi;
    float r = sin(colat);
    return vec3(r * cos(lon), -cos(colat), -r * sin(lon));
}

// Darkening factor 0..CLOUD_SHADOW_STRENGTH of the ground at bmCoords.
float CloudShadow(in vec2 bmCoords)
{
    // Uniform conditions: off skips the whole shadow, extra cloud taps included.
    if (clouds_mix <= 0.0 || cloud_height_km <= 0.0 || clouds_composite > 0.5)
        return 0.0;
    vec3 n = BmCoordsToNormal(bmCoords);
    float c = dot(n, sun_dir);
    float sunUp = smoothstep(0.0, 0.15, c);   // none on the night side
    if (sunUp <= 0.0)
        return 0.0;
    // Sun ray n + t*sun_dir meets the shell of radius 1+h: t² + 2ct = 2h + h².
    // Written as (2h + h²) / (c + sqrt(..)): the other form cancels in float32.
    float h = cloud_height_km / EARTH_RADIUS_KM;
    float t = (2.0 * h + h * h) / (c + sqrt(c * c + 2.0 * h + h * h));
    t = min(t, CLOUD_SHADOW_MAX_OFFSET_PER_HEIGHT * h);
    vec2 casterCoords = CalcBlueMarbleCoordsRound(normalize(n + t * sun_dir));
    float a = SampleCloudsAt(casterCoords).a;
    a = mix(a, pow(a, EPIC_CLOUD_ALPHA_POW), epic_look); // same as the visible cloud
    return CLOUD_SHADOW_STRENGTH * a * clouds_mix * sunUp;
}

vec3 RenderBlueMarble(in vec2 bmCoords)
{
    // His finished map, as is (the EPIC grade below still applies).
    if (clouds_composite > 0.5 && clouds_mix > 0.0) {
        vec3 composite = mix(pow(SampleGround(bmCoords), vec3(0.45)), SampleClouds(bmCoords).rgb, clouds_mix);
        return mix(composite, Saturate(composite, EPIC_SAT) * EPIC_GAIN * EPIC_WARM, epic_look);
    }
    vec3 ground = pow(SampleGround(bmCoords), vec3(0.45));
    if (epic_look > 0.0) {
        float land = 1.0 - SampleWater(bmCoords);
        vec3 sea = Saturate(ground, EPIC_GROUND_SAT) * EPIC_SEA_GAIN;
        vec3 soil = Saturate(ground, EPIC_LAND_SAT) * EPIC_LAND_GAIN;
        ground = mix(ground, mix(sea, soil, land), epic_look);
    }
    ground *= 1.0 - CloudShadow(bmCoords);
    vec3 col = ground;
    if (clouds_mix > 0.0) {
        vec4 clouds = SampleClouds(bmCoords);
        float a = mix(clouds.a, pow(clouds.a, EPIC_CLOUD_ALPHA_POW), epic_look);
        col = mix(ground, clouds.rgb, a * clouds_mix);
    }
    return mix(col, Saturate(col, EPIC_SAT) * EPIC_GAIN * EPIC_WARM, epic_look);
}

// Diffuse sun shading of Blue Marble + clouds: ambient + Lambert, one smooth
// curve across the terminator (no day/night seam), same on ground and clouds.
// The terminator gradient spans ±BM_TERMINATOR_DEG of sun elevation (≈ longitude
// at the equator): dark → the Lambert level there, then Lambert takes over.
const float BM_AMBIENT = 0.09;        // night-side floor on ground (sky / moon light)
const float BM_CLOUD_AMBIENT = 0.24;  // same on clouds: brighter, so they stay readable
const float BM_TERMINATOR_HALF = 0.05;
float BlueMarbleShade(float sunDot, float cloud)
{
    float ambient = mix(BM_AMBIENT, BM_CLOUD_AMBIENT, cloud);
    float edge = smoothstep(-BM_TERMINATOR_HALF, BM_TERMINATOR_HALF, sunDot);
    float lambert = edge * max(sunDot, BM_TERMINATOR_HALF);
    return ambient + (1.0 - ambient) * pow(lambert, EPIC_LIMB_POW);
}

float EpicCloudiness(vec3 rgb);

// Cloud share of a cloud-map texel: its alpha, or in composite mode (opaque everywhere) how cloud-like its colour is.
float CloudAlphaOf(in vec4 texel)
{
    return clouds_composite > 0.5 ? EpicCloudiness(texel.rgb) : texel.a;
}

// Share of live cloud in the shown Blue Marble pixel (as composed in RenderBlueMarble).
float BlueMarbleCloudAmount(in vec2 bmCoords)
{
    if (clouds_mix <= 0.0)
        return 0.0;
    if (clouds_composite > 0.5)
        return CloudAlphaOf(SampleClouds(bmCoords)) * clouds_mix;
    float a = SampleClouds(bmCoords).a;
    return mix(a, pow(a, EPIC_CLOUD_ALPHA_POW), epic_look) * clouds_mix;
}

// EPIC photos carry no cloud mask: clouds are the bright-ish, near-grey pixels
// (sea, land and vegetation are clearly more saturated). 0..1.
float EpicCloudiness(vec3 rgb)
{
    float mx = max(rgb.r, max(rgb.g, rgb.b));
    float sat = (mx - min(rgb.r, min(rgb.g, rgb.b))) / max(mx, 1e-4);
    float lum = dot(rgb, vec3(0.30, 0.59, 0.11));
    return (1.0 - smoothstep(0.10, 0.24, sat)) * smoothstep(0.07, 0.22, lum);
}
// Night-side EPIC (free-camera remnant, DSCOVR lift): clouds get this much extra.
const float EPIC_NIGHT_CLOUD_BOOST = 2.0;

// Globe-only: diffuse sun shading + Rayleigh-ish haze toward the limb.
// mu = cos(view angle) (1 = disc centre, 0 = limb).
vec3 AddLimbScattering(vec3 col, float mu, float sunDot, float cloud)
{
    if (epic_look <= 0.0)
        return col;
    float shade = BlueMarbleShade(sunDot, cloud);
    float lit = smoothstep(-BM_TERMINATOR_HALF, BM_TERMINATOR_HALF, sunDot);
    vec3 hazed = col * shade + EPIC_HAZE * pow(1.0 - mu, EPIC_HAZE_POW) * lit;
    return mix(col, hazed, epic_look);
}

float CloudCover(in vec2 bmCoords)
{
    return clouds_mix > 0.0 ? CloudAlphaOf(SampleClouds(bmCoords)) * clouds_mix : 0.0;
}

// Blinn-Phong sun glint over water, blocked by live clouds. EPIC already has
// the real glint, so this is for Blue Marble only. viewDir: ground space, to camera.
vec3 AddSunGlint(vec3 col, vec3 groundNormal, vec3 viewDir, vec2 bmCoords)
{
    if (glint_gain <= 0.0)
        return col;
    float water = SampleWater(bmCoords);
    if (water <= 0.0)
        return col;
    float nDotL = max(dot(groundNormal, sun_dir), 0.0);
    vec3 h = normalize(sun_dir + viewDir);
    float spec = pow(max(dot(groundNormal, h), 0.0), 120.0) * nDotL;
    return col + vec3(1.0, 0.97, 0.9) * spec * water
        * (1.0 - CloudCover(bmCoords)) * glint_gain;
}

vec2 CalcEpicCoordsRound(vec3 groundNormal, EPICImageInfo epicImage)
{
    // Epic image rotation from ground
    mat3 invCentroidMatrix = transpose(epicImage.centroid_matrix);
    vec3 epicNormal = groundNormal * invCentroidMatrix;
    return (epicNormal.xy * epicImage.earth_radius - 1.0) / 2.0; // override with rotated uv
}

vec3 CalcEpicCoordsMap(in vec2 uv, EPICImageInfo epicImage)
{
    vec2 lonLat = MapUvToLonLat(uv);
    float lonRad = lonLat.x;
    float latRad = lonLat.y;
    vec3 groundNormal;
    groundNormal.y = sin(latRad);
    float cosLat = cos(latRad);
    groundNormal.x = cosLat * cos(lonRad);
    groundNormal.z = - cosLat * sin(lonRad);
    // Epic image rotation from ground
    mat3 invCentroidMatrix = transpose(epicImage.centroid_matrix);
    vec3 epicNormal = groundNormal * invCentroidMatrix;

    // map crop (letterbox / pole margins outside y in [-1, 0])
    float cropFactor = step(-1.0, uv.y) * (1.0 - step(0.0, uv.y));
    epicNormal.z = mix(-1.0, epicNormal.z, cropFactor);
    return (epicNormal * epicImage.earth_radius - vec3(1.0, 1.0, 0.0)) / 2.0;
}

// Ground normal (the globe's convention, as CalcBlueMarbleCoordsRound reads it) of a map pixel.
vec3 MapGroundNormal(in vec2 uv)
{
    vec2 lonLat = MapUvToLonLat(uv);
    float cosLat = cos(lonLat.y);
    return vec3(cosLat * cos(lonLat.x), sin(lonLat.y), -cosLat * sin(lonLat.x));
}

vec3 RenderEpicImage(vec2 epicCoords, EPICImageInfo epicImage)
{
    if (!epicImage.hasTexture || !epicImage.hasData)
        return vec3(0.0);

    return texture(epicImage.texture, epicCoords).rgb;
}

float signedSqrt(float x) {
    return sign(x) * sqrt(abs(x));
}

// Valid coverage of an EPIC photo: camera-facing AND inside the unit disc.
// Sampling outside this (esp. z<0) yields a badly projected mirror of the disc.
float EpicFrontCoverage(vec3 groundNormal, EPICImageInfo img)
{
    if (!img.hasData)
        return 0.0;
    mat3 invCentroidMatrix = transpose(img.centroid_matrix);
    vec3 epicNormal = groundNormal * invCentroidMatrix;
    // Soften only on the front side — never blend into z<0 (mirror UVs).
    float softZ = mix(0.0, 0.04, camera_blend);
    float facing = smoothstep(0.0, softZ + 0.02, epicNormal.z);
    float r = length(epicNormal.xy);
    float inDisc = smoothstep(1.02, 0.98, r);
    return facing * inDisc;
}

// dayCol = sunlit composite; nightCol = darkened same-EPIC remnant (or black).
// Never re-project EPIC on the night half — nightCol must already be coverage-gated.
vec3 ApplyTerminator(vec3 dayCol, vec3 groundNormal, vec2 bmCoords, vec3 nightCol)
{
    float sunDot = dot(groundNormal, sun_dir);
    // Wide soft twilight band (terminator_width ≈ half-angle in radians near the limb).
    float w = max(terminator_width, 1e-4);
    float day = smoothstep(-w, w, sunDot);

    vec3 base = mix(nightCol, dayCol, day);

    // Dim city lights only on the true night side (not across the twilight band).
    vec3 nightLights = vec3(0.0);
    if (city_lights_gain > 0.0)
        nightLights = texture(texEarthLights, bmCoords).rgb * city_lights_gain
            * (1.0 - 0.7 * CloudCover(bmCoords));
    float lightsMask = smoothstep(0.02, -0.12, sunDot);
    return base + nightLights * lightsMask;
}

// Perspective (or near-ortho) sphere hit in view space. cam at (0,0,cam_distance).
// film = uv / earth_radius (limb near |film|≈1 in the ortho limit).
// Stereo: the eye sits at x = eye_offset (parallel axes, image panned so the Earth
// stays centred), the rays still go through the same film point.
// Closest-approach form: b*b - c cancels catastrophically at L1 (D ≈ 235).
bool IntersectEarth(vec2 film, out vec3 viewNormal, out float hitZ)
{
    float D = max(cam_distance, 1.001);
    vec3 ro = vec3(eye_offset, 0.0, D);
    // The point at depth eye_focus_z that the centred camera sees at this film point: every eye's ray goes
    // through it, so that plane is the one with no parallax (the sharp one on a Looking Glass).
    vec3 target = vec3(film * ((D - eye_focus_z) / D), eye_focus_z);
    vec3 d = target - ro;
    float dl = length(d);
    vec3 rd = d / dl;
    vec3 c = cross(ro, target) / dl;   // ro x rd
    float h = 1.0 - dot(c, c);
    if (h < 0.0) {
        viewNormal = vec3(0.0);
        hitZ = -1.0;
        return false;
    }
    viewNormal = cross(rd, c) - rd * sqrt(h);   // (ro - rd (rd.ro)) - rd sqrt(h)
    hitZ = viewNormal.z;
    return true;
}

// Classic ortho disk when nearly DSCVR, or when stand-off is so large that
// perspective ≈ ortho but ray hits flicker at the limb (float precision).
// Keep thresholds in sync with bt/utils.js ORTHO_CAMERA_BLEND / ORTHO_CAM_DISTANCE.
bool useOrthoEarthSphere()
{
    // A stereo eye is never ortho: its offset is what makes the two views differ.
    return eye_offset == 0.0 && (camera_blend < 0.05 || cam_distance >= 40.0);
}

// Set by Render(): false when the sample is safely inside/outside the plain
// globe disc, so the paused 2×2 supersample can be skipped for this pixel.
bool gNeedsAA;

vec4 Render(in vec2 fragCoord)
{
    gCloudsValid = false;
    gWaterValid = false;
    gNeedsAA = true;
    vec2 uv = fragCoordToUV(fragCoord);

    // View orientation (DSCVR lock or free GEO camera).
    mat3 viewMatrix = view_matrix;

    vec4 pivot_circle_color = vec4(0.0, 0.0, 0.0, 0.0);
    float pivot_circle_radius = zoomCircleRadius;
    float pivot_circle_descent = 200.0;
    float zoomBlend = zoomActive ? clamp(zoomFactor - 1.0, 0.0, 1.0) : 0.0;
    vec2 press_fragCoord = vec2(pivotScreenCoord.x, iResolution.y - pivotScreenCoord.y);

    if (zoomActive && mapFactor < 0.999)
    {
        // Globe zoom keeps pivotLatLonDeg under pivotScreenCoord (enables grab-pan).
        // If the pivot crosses the limb, clamp to the silhouette so zoom stays engaged
        // instead of falling back to a full-disk (unzoomed) view.
        vec2 nozoom_uv = uv;
        vec2 press_uv = fragCoordToUV(press_fragCoord);
        vec3 pivot_Ground = GeoLatLonDegToGroundNormal(pivotLatLonDeg);
        vec3 pivot_View = pivot_Ground * transpose(viewMatrix);

        const float horizonZ = 0.001;
        float xyLen = length(pivot_View.xy);
        if (pivot_View.z < horizonZ) {
            if (xyLen < 1e-6)
                pivot_View = vec3(0.0, 0.0, 1.0);
            else
                pivot_View = normalize(vec3(pivot_View.xy, horizonZ));
        } else {
            pivot_View = normalize(pivot_View);
        }

        // Film coords of the pivot: ortho = view.xy; perspective = P.xy * D/(D−P.z)
        // (same as bt/utils.js gCalculateScreenCoordFromLatLon). Mismatch here vs
        // IntersectEarth makes zoomed overlays drift in elevation under GEO tilt.
        vec2 pivot_uv;
        if (useOrthoEarthSphere()) {
            pivot_uv = pivot_View.xy * curr_epicImage.earth_radius;
        } else {
            float D = max(cam_distance, 1.001);
            float denom = D - pivot_View.z;
            vec2 film = abs(denom) > 1e-6
                ? pivot_View.xy * (D / denom)
                : pivot_View.xy;
            pivot_uv = film * curr_epicImage.earth_radius;
        }

        // Inverse of the screen zoom bt/utils.js applies to overlays and hit tests:
        //   D = U + t (zf - 1) (U - E) + t^2 (Q - E)
        // (D: zoomed pixel, U: unzoomed, E: pivot unzoomed, Q: pivot on screen,
        // t = zoomBlend). Equal to (D - Q) / zf + E at full zoom; in between a
        // plain lerp of the two would not match it, and overlays (the ISS orbit)
        // would float off the Earth while the zoom is changing.
        float zoomScale = 1.0 + zoomBlend * (zoomFactor - 1.0);
        uv = (uv
              - zoomBlend * zoomBlend * (press_uv - pivot_uv)
              + zoomBlend * (zoomFactor - 1.0) * pivot_uv) / zoomScale;

        if (showZoomCircle)
        {
            float pixelToUVFactor = 1.0 / min(iResolution.x, iResolution.y);
            float globeCircleRadius = pivot_circle_radius / max(zoomFactor - 1.0, 1e-3);
            float globeCircleDescent = pivot_circle_descent / max(zoomFactor - 1.0, 1e-3);
            pivot_circle_color.a =
                smoothstep(
                    globeCircleRadius * pixelToUVFactor,
                    (globeCircleRadius + globeCircleDescent) * pixelToUVFactor,
                    length(uv - pivot_uv)) * 0.9;
        }
    }

    // round normal from UV:
    float earth_radius = curr_epicImage.earth_radius;
    vec2 pixel_uv = uv / earth_radius;

    // Globe mode: skip expensive texture work outside the clip disk (octagon mesh may overshoot).
    // Use return instead of discard — discard breaks ANGLE/D3D11 pixel shader compilation.
    // Alpha 0 so the sky pass shows through when blending.
    float clipRadiusSq = earthClipMargin * earthClipMargin;
    float clipPad = mix(1.0, 1.15, camera_blend);
    // A quilt view with a shifted focus sees the globe off-centre on the film (up to ~eye angle x focus depth), so the disk is not clipped there.
    bool shiftedFocus = eye_focus_z != 0.0;
    if (!zoomActive && mapFactor < 0.01 && !shiftedFocus && dot(pixel_uv, pixel_uv) > clipRadiusSq * clipPad * clipPad) {
        gNeedsAA = false;
        return vec4(0.0);
    }

    // Plain ortho globe: the only hard edge is the limb (terminator, haze and
    // zoom circle are smooth), so supersample just the pixels near it.
    if (!zoomActive && mapFactor < 0.01 && useOrthoEarthSphere()) {
        float pxUv = 2.0 / (min(iResolution.x, iResolution.y) * earth_radius);
        gNeedsAA = abs(length(pixel_uv) - 1.0) < 2.0 * pxUv;
    }

    // DSCVR / map / zoom / far stand-off: classic orthographic sphere.
    // Close free-camera (GEO): perspective intersection.
    vec3 viewNormal;
    float hitZView;
    bool hitEarth;
    if (useOrthoEarthSphere()) {
        float z2 = 1.0 - dot(pixel_uv, pixel_uv);
        hitEarth = z2 >= 0.0;
        viewNormal = hitEarth ? vec3(pixel_uv, signedSqrt(z2)) : vec3(0.0);
        hitZView = hitEarth ? viewNormal.z : -1.0;
    } else {
        hitEarth = IntersectEarth(pixel_uv, viewNormal, hitZView);
        // Where the perspective ray misses but the film point is inside the unit disk, paint the ortho sphere
        // (hides float flicker at the limb of a centred view). Not for a quilt view with a shifted focus: its
        // true silhouette is off-centre on the film, and this would paint a fixed screen-pinned disk (a flat
        // "window" the globe seems to sit behind).
        if (!hitEarth && !shiftedFocus) {
            float z2 = 1.0 - dot(pixel_uv, pixel_uv);
            if (z2 >= 0.0) {
                viewNormal = vec3(pixel_uv, signedSqrt(z2));
                hitZView = viewNormal.z;
                hitEarth = true;
            }
        }
    }
    vec3 groundNormal = hitEarth ? (viewNormal * viewMatrix) : vec3(0.0, 0.0, -1.0);

    vec2 bmCoordsMap = vec2(0.0);
    vec2 epicCoords0Map = vec2(0.0);
    vec2 epicCoords1Map = vec2(0.0);
    vec3 mapHit = vec3(0.0, 0.0, -1.0);

    // Default disk: skip mercator / map-zoom UVs (mapFactor and zoomBlend are uniforms).
    if (mapFactor > 0.01 || zoomBlend > 0.0)
    {
        vec2 map_uv = ComputeMapUv(fragCoord);

        bmCoordsMap = CalcBlueMarbleCoordsMap(map_uv);
        epicCoords0Map = CalcEpicCoordsMap(map_uv, epicImage[0]).xy;
        epicCoords1Map = CalcEpicCoordsMap(map_uv, epicImage[1]).xy;
        mapHit = CalcEpicCoordsMap(map_uv, curr_epicImage);
        // The map shows the whole world: only its own crop (letterbox / pole margins)
        // cuts it, not the hemisphere EPIC sees (the rest is Blue Marble, as in free camera).
        mapHit.z = step(-1.0, map_uv.y) * (1.0 - step(0.0, map_uv.y)) * 2.0 - 1.0;

        // Zoomed map: one view at every zoom level (see MapZoomLonLat), not a mix of the
        // full map and the zoomed one.
        if (zoomBlend > 0.0)
        {
            vec2 lonLat = MapZoomLonLat(fragCoord, zoomBlend);
            vec3 geoNormal = GeoLatLonDegToGroundNormal(lonLat.yx * (180.0 / Pi));
            // x unwrapped (textures repeat in x): CalcBlueMarbleCoordsRound gives the same
            // texel but its x jumps by 1 at lon 0.
            bmCoordsMap = vec2(lonLat.x / (2.0 * Pi) + 0.5, 0.5 - lonLat.y / Pi);
            epicCoords0Map = CalcEpicCoordsRound(geoNormal, epicImage[0]);
            epicCoords1Map = CalcEpicCoordsRound(geoNormal, epicImage[1]);

            mat3 invView = transpose(viewMatrix);
            vec3 zoomEpicNormal = geoNormal * invView;
            mapHit = (zoomEpicNormal * curr_epicImage.earth_radius - vec3(1.0, 1.0, 0.0)) / 2.0;
            mapHit.z = 1.0;
            // Only remap groundNormal for map zoom: on the globe path this made the zoomed
            // globe jump to a mercator-like view.
            if (mapFactor > 0.5) {
                groundNormal = geoNormal;
                hitEarth = true;
                hitZView = 1.0;
            }
        }
        // Unzoomed map: the pixel's own ground normal drives the terminator and EPIC coverage.
        else if (mapFactor > 0.5) {
            groundNormal = MapGroundNormal(map_uv);
            hitEarth = true;
            hitZView = 1.0;
        }
    }

    vec2 bmCoordsRound = CalcBlueMarbleCoordsRound(groundNormal);
    vec2 epicCoords0Round = CalcEpicCoordsRound(groundNormal, epicImage[0]);
    vec2 epicCoords1Round = CalcEpicCoordsRound(groundNormal, epicImage[1]);
    // Prefer a select when fully in map mode so any globe-path NaNs cannot leak
    // through mix(a, b, 1) (NaN * 0 is still NaN in GLSL).
    vec2 bmCoords = bmCoordsRound;
    vec2 epicCoords0 = epicCoords0Round;
    vec2 epicCoords1 = epicCoords1Round;
    if (mapFactor > 0.999) {
        bmCoords = bmCoordsMap;
        epicCoords0 = epicCoords0Map;
        epicCoords1 = epicCoords1Map;
    } else if (mapFactor > 0.01) {
        bmCoords = mix(bmCoordsRound, bmCoordsMap, mapFactor);
        epicCoords0 = mix(epicCoords0Round, epicCoords0Map, mapFactor);
        epicCoords1 = mix(epicCoords1Round, epicCoords1Map, mapFactor);
    }

    vec3 bmImage = vec3(0.0);
    if (mixBmEpic < 0.99) {
        bmImage = RenderBlueMarble(bmCoords);
        // Globe: glint, sun shading and limb haze. Map: sun shading only (day / night, no
        // glint, no limb), so Blue Marble is dark on the night side as on the globe.
        bool flatMap = mapFactor > 0.5;
        if (hitEarth && (flatMap || mapFactor < 0.99)) {
            vec3 viewDirView = useOrthoEarthSphere()
                ? vec3(0.0, 0.0, 1.0)
                : normalize(vec3(eye_offset, 0.0, max(cam_distance, 1.001)) - viewNormal);
            vec3 globeImage = flatMap
                ? bmImage
                : AddSunGlint(bmImage, groundNormal, viewDirView * viewMatrix, bmCoords);
            globeImage = AddLimbScattering(globeImage,
                flatMap ? 1.0 : max(dot(viewNormal, viewDirView), 0.0), dot(groundNormal, sun_dir),
                BlueMarbleCloudAmount(bmCoords));
            bmImage = flatMap ? globeImage : mix(globeImage, bmImage, mapFactor);
        }
    }

    float mix01 = curr_epicImage.mix01;
    bool needEpic0 = mix01 < 0.995
        || !epicImage[1].hasTexture || !epicImage[1].hasData;
    bool needEpic1 = mix01 > 0.005
        || !epicImage[0].hasTexture || !epicImage[0].hasData;
    vec3 epicSample0 = vec3(0.0);
    vec3 epicSample1 = vec3(0.0);
    if (needEpic0)
        epicSample0 = RenderEpicImage(epicCoords0, epicImage[0]);
    if (needEpic1)
        epicSample1 = RenderEpicImage(epicCoords1, epicImage[1]);

    vec3 epicImageMix;
    float epicCov;
    if (camera_blend < 0.05 && mapFactor <= 0.5) {
        // Classic DSCVR compositing — do not use free-camera coverage weights.
        // (The map takes the free-camera path below: EPIC where it sees, Blue Marble and night elsewhere.)
        if (!epicImage[0].hasTexture || !epicImage[0].hasData)
            epicImageMix = epicSample1;
        else if (!epicImage[1].hasTexture || !epicImage[1].hasData)
            epicImageMix = epicSample0;
        else
            epicImageMix = mix(epicSample0, epicSample1, vec3(curr_epicImage.mix01));
        epicCov = 1.0;
    } else {
        // Free-camera: closest west/east EPIC discs, crossfaded by lon mix01.
        // Artificial terminator darkens night — do not suppress EPIC by sun here
        // (that forced a fallback look and fought closest-centroid selection).
        float cov0 = EpicFrontCoverage(groundNormal, epicImage[0]);
        float cov1 = EpicFrontCoverage(groundNormal, epicImage[1]);
        float has0 = (epicImage[0].hasTexture && epicImage[0].hasData) ? 1.0 : 0.0;
        float has1 = (epicImage[1].hasTexture && epicImage[1].hasData) ? 1.0 : 0.0;
        float w0 = (1.0 - curr_epicImage.mix01) * has0 * cov0;
        float w1 = curr_epicImage.mix01 * has1 * cov1;
        float wSum = w0 + w1;
        epicImageMix = (wSum > 1e-4)
            ? (epicSample0 * w0 + epicSample1 * w1) / wSum
            : vec3(0.0);
        epicCov = min(wSum, 1.0);

        float epicMixFree = mixBmEpic * epicCov;
        // Day: BM under EPIC limbs. Night: same coverage-gated EPIC, dimmed for lights
        // (no BM haze, no back-face UV — cov already zero outside the unit disc).
        vec3 dayComposite = mix(bmImage, epicImageMix, epicMixFree);
        vec3 nightComposite = epicImageMix * epicMixFree * night_epic_dim
            * (1.0 + EPIC_NIGHT_CLOUD_BOOST * EpicCloudiness(epicImageMix))
            + bmImage * (1.0 - epicMixFree);
        vec3 col = ApplyTerminator(dayComposite, groundNormal, bmCoords, nightComposite);

        float hitZ = mapFactor > 0.999 ? mapHit.z : mix(hitZView, mapHit.z, mapFactor);
        if (!hitEarth && mapFactor < 0.999)
            hitZ = -1.0;
        float cover = step(0.0, hitZ);
        col *= cover;

        if (showZoomCircle && zoomActive)
        {
            float mapCircleA =
                smoothstep(pivot_circle_radius, pivot_circle_radius + pivot_circle_descent,
                    length(fragCoord - press_fragCoord)) * 0.9;
            pivot_circle_color.a = mix(pivot_circle_color.a, mapCircleA, mapFactor);
            col = mix(col, pivot_circle_color.rgb, pivot_circle_color.a);
        }

        return vec4(col, cover);
    }

    float epicMix = mixBmEpic * epicCov;
    vec3 col = mix(bmImage, epicImageMix, epicMix);

    // Artificial day/night from fixed-time sun (free-camera only).
    // Classic path: black night base (no BM/EPIC haze outside free-cam coverage path).
    // mix(..., 0) still evaluates ApplyTerminator — skip it on the default disk.
    if (camera_blend > 0.0)
        col = mix(col, ApplyTerminator(col, groundNormal, bmCoords, bmImage * (1.0 - epicMix)), camera_blend);

    // DSCOVR: slightly lift natural EPIC on the night hemisphere (live-Earth modes).
    if (night_epic_lift > 0.0 && camera_blend < 0.05) {
        float sunDot = dot(groundNormal, sun_dir);
        float w = max(terminator_width, 1e-4);
        float night = 1.0 - smoothstep(-w, w, sunDot);
        col *= 1.0 + night * night_epic_lift
            * (1.0 + EPIC_NIGHT_CLOUD_BOOST * epicMix * EpicCloudiness(col));
    }

    // Sphere hit / map crop:
    float hitZ = mapFactor > 0.999 ? mapHit.z : mix(hitZView, mapHit.z, mapFactor);
    if (!hitEarth && mapFactor < 0.999)
        hitZ = -1.0;
    float cover = step(0.0, hitZ);
    col *= cover;

    if (showZoomCircle && zoomActive)
    {
        // Map zoom: screen-space circle around the pivot (radius already in canvas pixels).
        float mapCircleA =
            smoothstep(pivot_circle_radius, pivot_circle_radius + pivot_circle_descent,
                length(fragCoord - press_fragCoord)) * 0.9;
        pivot_circle_color.a = mix(pivot_circle_color.a, mapCircleA, mapFactor);
        col = mix(col, pivot_circle_color.rgb, pivot_circle_color.a);
    }

    return vec4(col, cover);
}

void main() 
{
    vec2 fragCoord = vertUV * iResolution.xy;

    vec4 centre = Render(fragCoord);
    if (earth_aa <= 1 || !gNeedsAA) {
        fragColor = centre;
        return;
    }

    vec4 tot = vec4(0.0);
    for (int m = 0; m < earth_aa; m++)
    for (int n = 0; n < earth_aa; n++)
    {
        vec2 o = vec2(float(m), float(n)) / float(earth_aa) - 0.5;
        tot += Render(fragCoord + o);
    }
    fragColor = tot / float(earth_aa * earth_aa);
}
