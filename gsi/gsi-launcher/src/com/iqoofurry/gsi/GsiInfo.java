package com.iqoofurry.gsi;

import java.io.BufferedReader;
import java.io.IOException;
import java.io.InputStream;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.regex.Pattern;

final class GsiInfo {
    private static final Pattern SHA256 = Pattern.compile("[0-9a-f]{64}");

    private final String name;
    private final boolean experimental;

    private GsiInfo(String name, boolean experimental) {
        this.name = name;
        this.experimental = experimental;
    }

    static Map<String, GsiInfo> loadProfiles(InputStream input) throws IOException {
        Map<String, GsiInfo> profiles = new HashMap<>();
        try (BufferedReader reader = new BufferedReader(
                new InputStreamReader(input, StandardCharsets.UTF_8))) {
            String line;
            while ((line = reader.readLine()) != null) {
                if (line.isEmpty() || line.startsWith("#")) continue;
                String[] entry = line.split("\\|", -1);
                if (entry.length != 5 || !SHA256.matcher(entry[0]).matches()) {
                    throw new IOException("Некорректная запись профиля GSI");
                }
                if ("-".equals(entry[1])) continue;
                if (profiles.put(entry[0], new GsiInfo(entry[2], "experimental".equals(entry[3]))) != null) {
                    throw new IOException("Повторный SHA-256 в списке профилей GSI");
                }
            }
        }
        return profiles;
    }

    /** Stage can still contain an older APK's registry and report a known hash as unsupported. */
    static void updateProfile(Map<String, String> status, Map<String, GsiInfo> profiles) {
        String hash = status.get("image_sha256");
        if (!hasImage(status) || hash == null || !SHA256.matcher(hash).matches()) return;

        GsiInfo profile = profiles.get(hash);
        if (profile == null) {
            status.put("image_profile", "unsupported");
            status.remove("image_experimental");
            return;
        }

        status.put("image_profile", "supported");
        status.put("image_profile_name", profile.name);
        status.put("image_experimental", profile.experimental ? "1" : "0");
    }

    static boolean hasImage(Map<String, String> status) {
        try {
            return "1".equals(status.get("image_present"))
                    && Long.parseLong(status.get("image_size")) > 0;
        } catch (NumberFormatException e) {
            return false;
        }
    }
}
