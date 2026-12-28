shader_type spatial;

// The ground of the tiles made by landcoverer. Same look and blending as terrain.gdshader, but with eleven slots, and the
// map is placed by world coordinates instead of the tile's UVs. tile_streamer.gd sets the map, its place and size, and
// fills the slots 5 to 11 that are left empty in the material with landcoverer's own textures.
/** Pixel value 1..11 is the slot. */
uniform sampler2D class_map : filter_nearest, repeat_disable;
/** World x and z of the map's north-west corner, and its size in metres. */
uniform vec2 map_origin = vec2(0.0);
uniform vec2 map_size = vec2(1.0);
uniform sampler2D tex_1 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // deciduous forest floor
uniform sampler2D tex_2 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // coniferous forest floor
uniform sampler2D tex_3 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // sparse, gravelly grass
uniform sampler2D tex_4 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // lawn, everything else
uniform sampler2D tex_5 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // meadow
uniform sampler2D tex_6 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // bare rock
uniform sampler2D tex_7 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // mossy rock
uniform sampler2D tex_8 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // sand
uniform sampler2D tex_9 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // reed bed
uniform sampler2D tex_10 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // garden soil
uniform sampler2D tex_11 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // marsh
uniform float tex_scale_m = 3.0;   // metres per texture repeat
/** How far the materials blend into each other, in pixels of the map. */
uniform float blend_pixels : hint_range(0.5, 3.0) = 2.5;
/** 0 = even blend. Higher values let the light and dark spots of the textures shape the border. */
uniform float blend_detail : hint_range(0.0, 1.0) = 0.6;

varying vec2 world_xz;

void vertex() {
	world_xz = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
}

// Adds one texture. Its brightness is compared with its own average, so that dark textures are not left behind.
void add(sampler2D tex, float share, vec2 t, vec2 dx, vec2 dy, inout vec3 colour, inout float total) {
	if (share <= 0.0) {
		return;
	}
	const vec3 luma = vec3(0.3, 0.6, 0.1);
	vec3 c = textureGrad(tex, t, dx, dy).rgb;
	float mean = dot(textureLod(tex, t, 16.0).rgb, luma);
	float detail = clamp(dot(c, luma) / max(mean, 0.001) - 1.0, -1.0, 1.0);
	float w = share * exp(detail * blend_detail * 4.0);
	colour += c * w;
	total += w;
}

void fragment() {
	// Share of each slot around the point: a smooth average of the 6 x 6 nearest map pixels.
	float w[12];
	for (int i = 0; i <= 11; i++) {
		w[i] = 0.0;
	}
	vec2 size = vec2(textureSize(class_map, 0));
	vec2 p = (world_xz - map_origin) / map_size * size - 0.5;
	vec2 base = floor(p);
	vec2 f = p - base;
	for (int y = -2; y <= 2; y += 2) {
		for (int x = -2; x <= 2; x += 2) {
			vec2 o = vec2(float(x), float(y));
			// four pixels at once, in the order (0,1) (1,1) (1,0) (0,0)
			vec4 id = round(textureGather(class_map, (base + o + 1.0) / size, 0) * 255.0);
			vec4 dx = o.x + vec4(0.0, 1.0, 1.0, 0.0) - f.x;
			vec4 dy = o.y + vec4(1.0, 1.0, 0.0, 0.0) - f.y;
			vec4 near = max(1.0 - (dx * dx + dy * dy) / (blend_pixels * blend_pixels), 0.0);
			near *= near;
			for (int k = 0; k < 4; k++) {
				w[clamp(int(id[k]), 0, 11)] += near[k];
			}
		}
	}
	vec2 t = world_xz / tex_scale_m;
	vec2 dx = dFdx(t);
	vec2 dy = dFdy(t);
	vec3 colour = vec3(0.0);
	float total = 0.0;
	add(tex_1, w[1], t, dx, dy, colour, total);
	add(tex_2, w[2], t, dx, dy, colour, total);
	add(tex_3, w[3], t, dx, dy, colour, total);
	add(tex_4, w[4] + w[0], t, dx, dy, colour, total);
	add(tex_5, w[5], t, dx, dy, colour, total);
	add(tex_6, w[6], t, dx, dy, colour, total);
	add(tex_7, w[7], t, dx, dy, colour, total);
	add(tex_8, w[8], t, dx, dy, colour, total);
	add(tex_9, w[9], t, dx, dy, colour, total);
	add(tex_10, w[10], t, dx, dy, colour, total);
	add(tex_11, w[11], t, dx, dy, colour, total);
	ALBEDO = colour / max(total, 0.0001);
	ROUGHNESS = 1.0;
}
