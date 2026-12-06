package com.iqoofurry.gsi;

import java.util.Map;

final class GsiInfo {
    // Образ, который предыдущие версии проверяли при установке.
    private static final String LEGACY_IMAGE_SIZE = "2733260800";
    private static final String LEGACY_IMAGE_SHA256 =
            "7b9ba62e8b48b6e40432be949ae0858a8971175c79502550e74691222d3889ff";

    private GsiInfo() {}

    static boolean isReady(Map<String, String> status) {
        return "1".equals(status.get("image_ready"))
                || (LEGACY_IMAGE_SIZE.equals(status.get("image_size"))
                && LEGACY_IMAGE_SHA256.equalsIgnoreCase(status.get("image_verified")));
    }
}
