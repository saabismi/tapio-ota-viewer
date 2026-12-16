shader_type spatial;

uniform sampler2D class_map : filter_nearest, repeat_disable;   // 8-bit grayscale, values 1..3
uniform sampler2D tex_1 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // sorakatto
uniform sampler2D tex_2 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // vaakalauta
uniform sampler2D tex_3 : source_color, filter_linear_mipmap_anisotropic, repeat_enable; // betoniseina
uniform float tex_scale_m = 4.0;   // metres per texture repeat

varying vec2 world_xz;

void vertex() {
	world_xz = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xz;
}

vec3 class_weights(vec2 uv) {
	ivec2 size = textureSize(class_map, 0);
	vec2 p = uv * vec2(size) - 0.5;
	ivec2 i0 = ivec2(floor(p));
	vec2 f = fract(p);
	vec3 w = vec3(0.0);
	for (int y = 0; y < 2; y++) {
		for (int x = 0; x < 2; x++) {
			ivec2 c = clamp(i0 + ivec2(x, y), ivec2(0), size - ivec2(1));
			int id = int(round(texelFetch(class_map, c, 0).r * 255.0));
			float wt = ((x == 0) ? 1.0 - f.x : f.x) * ((y == 0) ? 1.0 - f.y : f.y);
			if (id == 1) w.x += wt;
			else if (id == 2) w.y += wt;
			else if (id == 3) w.z += wt;
		}
	}
	return w;
}

void fragment() {
	vec3 w = class_weights(UV);
	float s = w.x + w.y + w.z;
	w = (s > 0.0001) ? w / s : vec3(1.0, 0.0, 0.0);
	vec2 t = world_xz / tex_scale_m;
	ALBEDO = texture(tex_1, t).rgb * w.x + texture(tex_2, t).rgb * w.y + texture(tex_3, t).rgb * w.z;
	ROUGHNESS = 1.0;
}


//void light() {
//	// Called for every pixel for every light affecting the material.
//	// Uncomment to replace the default light processing function with this one.
//}
