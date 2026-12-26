shader_type spatial;

// Land cover map: 8-bit grayscale, the pixel value (1..4) is the class. Import it with Compress > Mode "Lossless"
// and without mipmaps, because VRAM compression changes the values.
uniform sampler2D class_map : filter_nearest, repeat_disable;
uniform sampler2D tex_1 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // deciduous forest floor
uniform sampler2D tex_2 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // coniferous forest floor
uniform sampler2D tex_3 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // sparse, gravelly grass
uniform sampler2D tex_4 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // lawn, everything else
uniform float tex_scale_m = 4.0;   // metres per texture repeat
/** How far the materials blend into each other, in pixels of the map. */
uniform float blend_pixels : hint_range(0.5, 3.0) = 2.5;
/** 0 = even blend. Higher values let the light and dark spots of the textures shape the border. */
uniform float blend_detail : hint_range(0.0, 1.0) = 0.6;

varying vec2 world_xz;

void vertex() {
	world_xz = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
}

// Share of each class around a point: a smooth average of the 6 x 6 nearest map pixels.
vec4 class_weights(vec2 uv) {
	vec2 size = vec2(textureSize(class_map, 0));
	vec2 p = uv * size - 0.5;
	vec2 base = floor(p);
	vec2 f = p - base;
	vec4 w = vec4(0.0);
	for (int y = -2; y <= 2; y += 2) {
		for (int x = -2; x <= 2; x += 2) {
			vec2 o = vec2(float(x), float(y));
			// four pixels at once, in the order (0,1) (1,1) (1,0) (0,0)
			vec4 id = round(textureGather(class_map, (base + o + 1.0) / size, 0) * 255.0);
			vec4 dx = o.x + vec4(0.0, 1.0, 1.0, 0.0) - f.x;
			vec4 dy = o.y + vec4(1.0, 1.0, 0.0, 0.0) - f.y;
			vec4 near = max(1.0 - (dx * dx + dy * dy) / (blend_pixels * blend_pixels), 0.0);
			near *= near;
			w += vec4(
					dot(near, vec4(equal(id, vec4(1.0)))),
					dot(near, vec4(equal(id, vec4(2.0)))),
					dot(near, vec4(equal(id, vec4(3.0)))),
					dot(near, vec4(equal(id, vec4(4.0)))));
		}
	}
	float sum = w.x + w.y + w.z + w.w;
	return sum > 0.0001 ? w / sum : vec4(0.0, 0.0, 0.0, 1.0);
}

void fragment() {
	vec4 w = class_weights(UV);
	vec2 t = world_xz / tex_scale_m;
	vec3 c1 = texture(tex_1, t).rgb;
	vec3 c2 = texture(tex_2, t).rgb;
	vec3 c3 = texture(tex_3, t).rgb;
	vec3 c4 = texture(tex_4, t).rgb;
	// Compare each texture's brightness with its own average, so that dark textures are not left behind.
	const vec3 luma = vec3(0.3, 0.6, 0.1);
	vec4 bright = vec4(dot(c1, luma), dot(c2, luma), dot(c3, luma), dot(c4, luma));
	vec4 mean = vec4(
			dot(textureLod(tex_1, t, 16.0).rgb, luma), dot(textureLod(tex_2, t, 16.0).rgb, luma),
			dot(textureLod(tex_3, t, 16.0).rgb, luma), dot(textureLod(tex_4, t, 16.0).rgb, luma));
	vec4 detail = clamp(bright / max(mean, vec4(0.001)) - 1.0, -1.0, 1.0);
	w *= exp(detail * blend_detail * 4.0);
	w /= w.x + w.y + w.z + w.w;
	ALBEDO = c1 * w.x + c2 * w.y + c3 * w.z + c4 * w.w;
	ROUGHNESS = 1.0;
}
