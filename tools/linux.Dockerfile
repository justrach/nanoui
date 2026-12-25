# A Linux desktop for nanoui's tests: GTK 3 and 4, WebKitGTK for each, SDL 2, fonts, and
# a virtual display (Xvfb) so windows open without a screen. Binaries are built on
# the host (zig build -Dtarget=aarch64-linux-gnu) and mounted in.
FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    libgtk-3-0t64 libgtk-4-1 libwebkit2gtk-4.1-0 libwebkitgtk-6.0-4 libegl1 libegl-mesa0 libgles2 libgl1-mesa-dri libsdl2-2.0-0 fonts-dejavu-core fonts-noto-core fonts-noto-cjk fonts-noto-color-emoji dbus xvfb xauth x11-utils imagemagick xdotool zsh vim less python3 git curl ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /work
