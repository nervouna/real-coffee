FROM ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends \
    adwaita-icon-theme ca-certificates dbus-bin dbus-daemon fonts-dejavu-core libgtk-4-1 python3 wayland-utils weston && \
    useradd --uid 10001 --user-group --no-create-home fixture && \
    dbus-uuidgen > /etc/machine-id && rm -rf /var/lib/apt/lists/*
USER 10001:10001
